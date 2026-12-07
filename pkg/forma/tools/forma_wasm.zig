//! wasm32-freestanding entry point for the Forma JavaScript ABI.
//! Inputs are borrowed for the duration of a call. The result view lives until
//! the next result-producing call (copy it before another call).
//! Result-producing exports return the byte length on success or error; check
//! forma_result_is_err before decoding. Do not deallocate the result view.
//! Calls are synchronous and non-reentrant; each instance owns its sessions.
const std = @import("std");
const lang = @import("zigui_forma_lang");
const scene_mod = @import("zigui_forma_scene");
const formats = @import("zigui_forma_formats");
const render = @import("zigui_forma_render");
const mesh_mod = @import("zigui_forma_mesh");
const observation_json = @import("observation_json.zig");

const Scene = scene_mod.Scene;
const Diagnostic = scene_mod.Diagnostic;
const Mesh = mesh_mod.Mesh;
const Invariants = mesh_mod.Invariants;
const Json = std.json.Stringify;
const gpa = std.heap.wasm_allocator;

var inputs: std.AutoHashMapUnmanaged(usize, []u8) = .empty;
var sessions: std.AutoHashMapUnmanaged(u32, Scene) = .empty;
var next_id: u32 = 1;
var result: []const u8 = "";
var result_owned = false;
var result_error = false;

export fn forma_alloc(len: usize) usize {
    if (len == 0) return 0;
    // The reference JS wrapper constructs a view even on nonempty OOM. Trap
    // instead of returning 0 and allowing it to write into low linear memory.
    const bytes = gpa.alloc(u8, len) catch @trap();
    const ptr = @intFromPtr(bytes.ptr);
    inputs.put(gpa, ptr, bytes) catch {
        gpa.free(bytes);
        @trap();
    };
    return ptr;
}

export fn forma_dealloc(ptr: usize, len: usize) void {
    const bytes = inputs.get(ptr) orelse return;
    if (bytes.len != len) return;
    _ = inputs.remove(ptr);
    gpa.free(bytes);
}

fn input(ptr: usize, len: usize) ![]const u8 {
    if (len == 0) return "";
    const bytes = inputs.get(ptr) orelse return error.InvalidInputBuffer;
    if (len > bytes.len) return error.InvalidInputBuffer;
    const text = bytes[0..len];
    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
    return text;
}

export fn forma_result_ptr() usize {
    return if (result.len == 0) 0 else @intFromPtr(result.ptr);
}

export fn forma_result_len() usize {
    return result.len;
}

export fn forma_result_is_err() u32 {
    return @intFromBool(result_error);
}

fn setResult(bytes: []const u8, owned: bool, is_err: bool) u32 {
    if (result_owned) gpa.free(result);
    result = bytes;
    result_owned = owned;
    result_error = is_err;
    return @intCast(bytes.len);
}

fn fail(err: anyerror) u32 {
    return setResult(@errorName(err), false, true);
}

fn failDiagnostic(err: anyerror, diag: *Diagnostic) u32 {
    if (diag.message.len == 0) return fail(err);
    const message = diag.message;
    diag.* = .empty;
    return setResult(message, true, true);
}

export fn forma_session_new() u32 {
    // Zero indicates allocation/handle exhaustion. Never reuse a stale handle.
    if (next_id == 0) {
        _ = fail(error.SessionIdsExhausted);
        return 0;
    }
    const id = next_id;
    sessions.put(gpa, id, .{ .strict_manifold = true }) catch |err| {
        _ = fail(err);
        return 0;
    };
    next_id +%= 1;
    return id;
}

export fn forma_session_free(id: u32) void {
    var removed = sessions.fetchRemove(id) orelse return;
    removed.value.deinit(gpa);
    if (sessions.count() == 0) sessions.clearAndFree(gpa);
}

export fn forma_session_eval(id: u32, ptr: usize, len: usize, dialect: u32, strict: u32) u32 {
    const scene = sessions.getPtr(id) orelse return fail(error.InvalidSession);
    const mode = parseDialect(dialect) orelse return fail(error.UnsupportedDialect);
    const code = input(ptr, len) catch |err| return fail(err);
    var diag: Diagnostic = .empty;
    defer diag.deinit(gpa);
    const previous_strict = scene.strict_manifold;
    scene.strict_manifold = strict != 0;
    defer scene.strict_manifold = previous_strict;
    var obs = lang.evalDialect(gpa, scene, code, &diag, mode, null) catch |err| return failDiagnostic(err, &diag);
    defer obs.deinit(gpa);
    return observationResult(scene, &obs);
}

export fn forma_session_inspect(id: u32) u32 {
    const scene = sessions.getPtr(id) orelse return fail(error.InvalidSession);
    var obs = Scene.observe(gpa, scene, 0, null) catch |err| return fail(err);
    defer obs.deinit(gpa);
    return observationResult(scene, &obs);
}

fn observationResult(scene: *const Scene, obs: *const Scene.Observation) u32 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    observation_json.write(gpa, scene, obs, &out.writer) catch |err| return fail(err);
    const bytes = out.toOwnedSlice() catch |err| return fail(err);
    return setResult(bytes, true, false);
}

export fn forma_session_tx(id: u32, action_ptr: usize, action_len: usize, tag_ptr: usize, tag_len: usize) u32 {
    const scene = sessions.getPtr(id) orelse return fail(error.InvalidSession);
    const action = input(action_ptr, action_len) catch |err| return fail(err);
    const tag = input(tag_ptr, tag_len) catch |err| return fail(err);
    var diag: Diagnostic = .empty;
    defer diag.deinit(gpa);
    const message = scene.tx(gpa, action, if (tag.len == 0) "default" else tag, &diag) catch |err|
        return failDiagnostic(err, &diag);
    return setResult(message, true, false);
}

const Format = enum {
    glb,
    obj,
    stl,
    @"3mf",
    step,
    stp,
    svg,
    png,

    fn parse(name: []const u8) ?Format {
        const extension = std.mem.trimStart(u8, name, ".");
        inline for (@typeInfo(Format).@"enum".field_names) |field| {
            if (std.ascii.eqlIgnoreCase(field, extension)) return @field(Format, field);
        }
        return null;
    }
};

export fn forma_session_export(id: u32, ext_ptr: usize, ext_len: usize, part_ptr: usize, part_len: usize, size: u32) u32 {
    const scene = sessions.getPtr(id) orelse return fail(error.InvalidSession);
    const ext = input(ext_ptr, ext_len) catch |err| return fail(err);
    const format = Format.parse(ext) orelse return fail(error.UnsupportedExtension);
    const part = input(part_ptr, part_len) catch |err| return fail(err);
    var merged: Mesh = .empty;
    defer merged.deinit(gpa);
    const mesh = scene.exportMesh(gpa, if (part.len == 0) null else part, &merged) catch |err| return fail(err);
    const encoded: (formats.Error || render.Error)![]u8 = switch (format) {
        .png => render.png(gpa, mesh, if (size == 0) 512 else size),
        .svg => render.svg(gpa, mesh, if (part.len == 0) "FORMA PART" else part),
        .glb => formats.encode(gpa, mesh, .glb),
        .obj => formats.encode(gpa, mesh, .obj),
        .stl => formats.encode(gpa, mesh, .stl),
        .@"3mf" => formats.encode(gpa, mesh, .three_mf),
        .step, .stp => formats.encode(gpa, mesh, .step),
    };
    const bytes = encoded catch |err| return fail(err);
    return setResult(bytes, true, false);
}

export fn forma_session_invariants(id: u32, ptr: usize, len: usize) u32 {
    const scene = sessions.getPtr(id) orelse return fail(error.InvalidSession);
    const name = input(ptr, len) catch |err| return fail(err);
    var merged: Mesh = .empty;
    defer merged.deinit(gpa);
    const mesh = scene.exportMesh(gpa, if (name.len == 0) null else name, &merged) catch |err| return fail(err);
    var inv = Invariants.compute(gpa, mesh) catch |err| return fail(err);
    defer inv.deinit(gpa);
    const bytes = Json.valueAlloc(gpa, observation_json.MeshReport{ .inv = &inv }, .{}) catch |err| return fail(err);
    return setResult(bytes, true, false);
}

export fn forma_spec(dialect: u32, gbnf: u32) u32 {
    const mode = parseDialect(dialect) orelse return fail(error.UnsupportedDialect);
    const spec = lang.spec(mode, null, gbnf != 0) orelse return fail(error.UnsupportedSpec);
    return setResult(spec, false, false);
}

fn parseDialect(code: u32) ?lang.Dialect {
    return switch (code) {
        0 => .pipe,
        1 => .compact,
        else => null,
    };
}
