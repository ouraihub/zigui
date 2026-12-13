//! JSON endpoints. Each evaluation uses a fresh scene and only its own uploaded assets.

const std = @import("std");
const lang = @import("zigui_forma_lang");
const scene_mod = @import("zigui_forma_scene");
const geo = @import("zigui_forma_mesh");
const modeling = @import("zigui_forma_modeling");
const formats = @import("zigui_forma_formats");
const observation_json = @import("observation_json.zig");
const Response = @import("ServerResponse.zig");
const mesh_export = @import("server_export.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Value = std.json.Value;
const failure = Response.failure;
const elapsed = mesh_export.elapsed;
const exportMesh = mesh_export.exportMesh;

/// Endpoints accepting a JSON body.
pub const Endpoint = enum { eval, process };

/// Errors not represented by an application-level HTTP response.
pub const Error = geo.Mesh.Error || Allocator.Error || Io.Writer.Error;

/// Parse and execute one POST. JSON data and diagnostics borrow the request arena.
pub fn post(
    scratch: Allocator,
    gpa: Allocator,
    io: Io,
    endpoint: Endpoint,
    body: []const u8,
) Error!Response {
    const start = Io.Clock.awake.now(io);
    const data = std.json.parseFromSliceLeaky(Value, scratch, body, .{
        .duplicate_field_behavior = .use_last,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return failure(
            scratch,
            .bad_request,
            try std.fmt.allocPrint(scratch, "invalid JSON: {s}", .{@errorName(err)}),
        ),
    };
    return switch (endpoint) {
        .eval => eval(scratch, gpa, io, start, data),
        .process => process(scratch, gpa, io, start, data),
    };
}

fn field(value: Value, key: []const u8) Value {
    return if (value == .object) value.object.get(key) orelse .null else .null;
}

fn string(value: Value) ?[]const u8 {
    return if (value == .string) value.string else null;
}

fn boolean(value: Value) ?bool {
    return if (value == .bool) value.bool else null;
}

fn uint(value: Value) ?usize {
    return switch (value) {
        .integer => std.math.cast(usize, value.integer),
        .number_string => std.fmt.parseInt(usize, value.number_string, 10) catch null,
        else => null,
    };
}

fn number(value: Value) ?f64 {
    return switch (value) {
        .integer => @floatFromInt(value.integer),
        .float => value.float,
        .number_string => blk: {
            const val = std.fmt.parseFloat(f64, value.number_string) catch break :blk null;
            break :blk if (std.math.isFinite(val)) val else null;
        },
        else => null,
    };
}

fn base64(gpa: Allocator, text: []const u8) ![]u8 {
    // Only copy when converting URL-safe or wrapped input to the standard alphabet.
    const normalized: ?[]u8 = for (text) |c| {
        if (std.ascii.isWhitespace(c) or c == '-' or c == '_') break try gpa.alloc(u8, text.len);
    } else null;
    defer if (normalized) |buf| gpa.free(buf);
    const src = if (normalized) |buf| blk: {
        var n: usize = 0;
        for (text) |c| {
            if (std.ascii.isWhitespace(c)) continue;
            buf[n] = switch (c) {
                '-' => '+',
                '_' => '/',
                else => c,
            };
            n += 1;
        }
        break :blk buf[0..n];
    } else text;
    const decoder = if (std.mem.endsWith(u8, src, "="))
        std.base64.standard.Decoder
    else
        std.base64.standard_no_pad.Decoder;
    const bytes = try gpa.alloc(u8, try decoder.calcSizeForSlice(src));
    errdefer gpa.free(bytes);
    try decoder.decode(bytes, src);
    return bytes;
}

const Assets = std.StringHashMapUnmanaged([]const u8);

fn loadAsset(
    context: *anyopaque,
    gpa: Allocator,
    path: []const u8,
    yup: ?bool,
    op_id: u32,
) !geo.Mesh {
    const assets: *const Assets = @ptrCast(@alignCast(context));
    const data = assets.get(path) orelse return error.FilesystemImportDisabled;
    const ext = std.fs.path.extension(path);
    const fmt = if (ext.len == 0) .glb else try formats.fromPath(ext);
    return formats.decode(gpa, data, fmt, .{ .yup = if (fmt == .glb) yup else null }, op_id);
}

fn eval(
    scratch: Allocator,
    gpa: Allocator,
    io: Io,
    start: Io.Timestamp,
    data: Value,
) Error!Response {
    const code = string(field(data, "code")) orelse
        return failure(scratch, .bad_request, "missing 'code' string");
    const dialect_name = string(field(data, "dialect")) orelse "pipe";
    const dialect = lang.Dialect.parse(dialect_name) orelse return failure(
        scratch,
        .bad_request,
        try std.fmt.allocPrint(scratch, "unknown dialect '{s}' (use 'pipe' or 'compact')", .{
            dialect_name,
        }),
    );
    const fmt = std.mem.trimStart(u8, string(field(data, "format")) orelse "json", ".");
    const part = string(field(data, "part"));
    var scene: scene_mod.Scene = .{
        .strict_manifold = boolean(field(data, "strict")) orelse true,
        .max_statements = 1024,
    };
    defer scene.deinit(gpa);
    var diag: scene_mod.Diagnostic = .empty;
    defer diag.deinit(gpa);
    var assets: Assets = .empty;
    const uploads = field(data, "assets");
    if (uploads == .object) {
        var it = uploads.object.iterator();
        while (it.next()) |entry| {
            const encoded = string(entry.value_ptr.*) orelse continue;
            const decoded = base64(scratch, encoded) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return failure(
                    scratch,
                    .bad_request,
                    try std.fmt.allocPrint(scratch, "asset '{s}' base64 decode: {s}", .{
                        entry.key_ptr.*, @errorName(err),
                    }),
                ),
            };
            try assets.put(scratch, entry.key_ptr.*, decoded);
        }
    }
    const loader: lang.Loader = .{ .context = &assets, .load = loadAsset };
    var obs = lang.evalDialect(gpa, &scene, code, &diag, dialect, loader) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        const message = if (diag.message.len == 0) @errorName(err) else diag.message;
        return failure(scratch, .unprocessable_entity, message);
    };
    defer obs.deinit(gpa);
    if (std.ascii.eqlIgnoreCase(fmt, "json") or std.ascii.eqlIgnoreCase(fmt, "text")) {
        const ms = elapsed(io, start);
        obs.elapsed_ms = @round(ms * 100) / 100;
        var body: Io.Writer.Allocating = .init(scratch);
        errdefer body.deinit();
        try observation_json.write(gpa, &scene, &obs, &body.writer);
        return .{ .body = try body.toOwnedSlice(), .elapsed_ms = ms };
    }
    var merged: geo.Mesh = .empty;
    defer merged.deinit(gpa);
    const mesh = scene.exportMesh(gpa, part, &merged) catch |err| switch (err) {
        error.NoParts => return failure(scratch, .unprocessable_entity, "empty scene"),
        error.UnknownPart => return failure(
            scratch,
            .unprocessable_entity,
            try std.fmt.allocPrint(scratch, "unknown part '{s}'", .{part.?}),
        ),
        else => |mesh_err| return mesh_err,
    };
    return exportMesh(scratch, gpa, io, start, mesh, fmt, size(data), part orelse "FORMA PART");
}

fn size(data: Value) usize {
    return std.math.clamp(uint(field(data, "size")) orelse 512, 128, 2048);
}

fn process(
    scratch: Allocator,
    gpa: Allocator,
    io: Io,
    start: Io.Timestamp,
    data: Value,
) Allocator.Error!Response {
    const text = string(field(data, "asset_base64")) orelse
        return failure(scratch, .bad_request, "missing 'asset_base64'");
    const raw = base64(gpa, text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return failure(scratch, .bad_request, @errorName(err)),
    };
    defer gpa.free(raw);
    const input = string(field(data, "input_format")) orelse "glb";
    const in_fmt = mesh_export.extensionEnum(
        formats.ImportFormat,
        std.mem.trimStart(u8, input, "."),
    ) orelse return failure(
        scratch,
        .unprocessable_entity,
        "unsupported input format (use glb, obj, or stl)",
    );
    const out_fmt = std.mem.trimStart(u8, string(field(data, "output_format")) orelse "glb", ".");
    var mesh = formats.decode(gpa, raw, in_fmt, .{
        .yup = if (in_fmt == .glb) boolean(field(data, "yup")) else null,
    }, 0) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return failure(scratch, .unprocessable_entity, @errorName(err));
    };
    defer mesh.deinit(gpa);

    const scale = field(data, "scale");
    if (scale == .array and scale.array.items.len == 3) {
        const a = scale.array.items;
        const s = geo.Vec3.init(
            number(a[0]) orelse 1,
            number(a[1]) orelse 1,
            number(a[2]) orelse 1,
        );
        if (@abs(s.x) > 1e-6 and @abs(s.y) > 1e-6 and @abs(s.z) > 1e-6) mesh.scaleBy(s);
    }
    if (boolean(field(data, "center_z0")) orelse false) {
        const bounds = mesh.aabb();
        const center = bounds.center();
        mesh.translate(.init(-center.x, -center.y, -bounds.min.z));
    }
    for (mesh.verts.items) |v| {
        if (!v.isFinite()) return failure(
            scratch,
            .unprocessable_entity,
            "scale or centering produced non-finite geometry",
        );
    }
    if (number(field(data, "decimate"))) |ratio| {
        const target = uint(field(data, "target_faces"));
        const simplified = modeling.surface_features.decimate(
            gpa,
            &mesh,
            ratio,
            target,
            1,
        ) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return failure(scratch, .unprocessable_entity, @errorName(err));
        };
        mesh.deinit(gpa);
        mesh = simplified;
    }
    return exportMesh(scratch, gpa, io, start, &mesh, out_fmt, size(data), "PROCESSED ITEM");
}
