//! Line-delimited MCP over stdio. One scene per server process.
const std = @import("std");
const lang = @import("zigui_forma_lang");
const scene_mod = @import("zigui_forma_scene");
const Scene = scene_mod.Scene;
const Diagnostic = scene_mod.Diagnostic;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Value = std.json.Value;
const eq = std.mem.eql;

const tools_json =
    \\[
    \\ {"name":"eval","description":"Run a transactional modeling script, Z-up in meters. Default dialect: Forma-Pipe (name = primitive(...) | operation(...)); optionally use compact. Strict by default. Use inspect(topic=\"pipe\") for syntax.","inputSchema":{"type":"object","properties":{"code":{"type":"string"},"strict":{"type":"boolean","default":true},"dialect":{"type":"string","enum":["pipe","compact"]}},"required":["code"]}},
    \\ {"name":"inspect","description":"Inspect the scene or get language help by topic: pipe, compact, deform, curves, uv, remesh, scene.","inputSchema":{"type":"object","properties":{"topic":{"type":"string"}}}},
    \\ {"name":"tx","description":"Save or restore a checkpoint, undo, or reset the scene. Use a checkpoint before complex edits; reset clears all history.","inputSchema":{"type":"object","properties":{"action":{"type":"string","enum":["checkpoint","rollback","undo","reset"]},"tag":{"type":"string","default":"default"}},"required":["action"]}},
    \\ {"name":"export","description":"Write GLB, STEP/STP, 3MF, STL, OBJ, SVG, PNG or .blend (requires Blender). Defaults to the last modified part; scene:true exports all parts as separate GLB nodes. Parent directory must exist; no overwrite.","inputSchema":{"type":"object","properties":{"path":{"type":"string"},"part":{"type":"string"},"scene":{"type":"boolean"},"size":{"type":"integer","minimum":128,"maximum":2048,"default":512}},"required":["path"]}}
    \\]
;

const Export = fn (std.process.Init, *const Scene, []const u8, ?[]const u8, usize, bool, *Diagnostic, *Writer) anyerror!void;
const empty_scene: Scene = .{ .strict_manifold = true };

pub fn run(init: std.process.Init, loader: lang.Loader, comptime exportPart: Export) !void {
    const gpa = init.gpa;
    const buffer = try gpa.alloc(u8, 256 << 10);
    defer gpa.free(buffer);
    var input = std.Io.File.stdin().readerStreaming(init.io, buffer);
    var out_buffer: [4096]u8 = undefined;
    var output = std.Io.File.stdout().writerStreaming(init.io, &out_buffer);
    var scene = empty_scene;
    defer scene.deinit(gpa);
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const tools = try std.json.parseFromSlice(Value, gpa, tools_json, .{});
    defer tools.deinit();

    while (true) {
        const line = input.interface.takeDelimiter('\n') catch |err| switch (err) {
            error.ReadFailed => return err,
            error.StreamTooLong => {
                _ = input.interface.discardDelimiterInclusive('\n') catch |discard_err| switch (discard_err) {
                    error.EndOfStream => return,
                    else => |e| return e,
                };
                try rpcError(&output.interface, .null, -32700, "Request exceeds 256 KiB");
                continue;
            },
        } orelse return;
        if (std.mem.trim(u8, line, " \t\r").len == 0) continue;
        try handle(init, loader, scratch.allocator(), &output.interface, &scene, line, tools.value, exportPart);
        _ = scratch.reset(.free_all);
    }
}

fn handle(init: std.process.Init, loader: lang.Loader, scratch: Allocator, out: *Writer, scene: *Scene, line: []const u8, tools: Value, comptime exportPart: Export) !void {
    const gpa = init.gpa;
    const request = std.json.parseFromSliceLeaky(Value, scratch, line, .{ .max_value_len = line.len }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return rpcError(out, .null, -32700, "Invalid JSON"),
    };
    const id = field(request, "id");
    const valid_id = if (id) |v| v == .string or v == .integer or v == .null else true;
    const method = text(field(request, "method")) orelse "";
    if (!valid_id or method.len == 0 or !eq(u8, text(field(request, "jsonrpc")) orelse "", "2.0"))
        return rpcError(out, .null, -32600, "Invalid request");
    const reply_id = id orelse return; // Notifications have no response and cannot call tools.
    const params = field(request, "params") orelse .null;
    if (eq(u8, method, "initialize")) {
        const requested = text(field(params, "protocolVersion")) orelse "";
        const version = if (eq(u8, requested, "2024-11-05") or eq(u8, requested, "2025-03-26")) requested else "2025-06-18";
        return result(out, reply_id, .{
            .protocolVersion = version,
            .capabilities = .{ .tools = Value{ .object = .{} } },
            .serverInfo = .{ .name = "zigui-forma", .version = "0.1.0" },
        });
    }
    if (eq(u8, method, "ping")) return result(out, reply_id, Value{ .object = .{} });
    if (eq(u8, method, "tools/list")) return result(out, reply_id, .{ .tools = tools });
    if (!eq(u8, method, "tools/call")) return rpcError(out, reply_id, -32601, "Method not found");

    const name = text(field(params, "name")) orelse return rpcError(out, reply_id, -32602, "Expected tool name");
    const args = field(params, "arguments") orelse Value{ .object = .{} };
    if (args != .object) return rpcError(out, reply_id, -32602, "Expected arguments object");
    var diag: Diagnostic = .empty;
    defer diag.deinit(gpa);
    var body = Writer.Allocating.init(scratch);
    const failed = blk: {
        call(init, loader, scene, name, args, &diag, &body.writer, exportPart) catch |err| {
            body.clearRetainingCapacity();
            try body.writer.print("ERR: {s}", .{if (diag.message.len != 0) diag.message else @errorName(err)});
            break :blk true;
        };
        break :blk false;
    };
    return result(out, reply_id, .{ .content = .{.{ .type = "text", .text = body.written() }}, .isError = failed });
}

fn call(init: std.process.Init, loader: lang.Loader, scene: *Scene, name: []const u8, args: Value, diag: *Diagnostic, out: *Writer, comptime exportPart: Export) !void {
    const gpa = init.gpa;
    if (eq(u8, name, "eval")) {
        const code = text(field(args, "code")) orelse return error.ExpectedCode;
        const strict = field(args, "strict") orelse Value{ .bool = true };
        if (strict != .bool) return error.ExpectedBooleanStrict;
        const dialect = if (field(args, "dialect")) |d| lang.Dialect.parse(text(d) orelse return error.InvalidDialect) orelse return error.InvalidDialect else .pipe;
        const old = scene.strict_manifold;
        scene.strict_manifold = strict.bool;
        defer scene.strict_manifold = old;
        var obs = try lang.evalDialect(gpa, scene, code, diag, dialect, loader);
        defer obs.deinit(gpa);
        return obs.writeText(out);
    }
    if (eq(u8, name, "inspect")) {
        if (field(args, "topic")) |topic| {
            const help = lang.spec(.pipe, text(topic) orelse return error.ExpectedTopic, false) orelse return error.UnknownTopic;
            return out.writeAll(help);
        }
        var obs = try Scene.observe(gpa, scene, 0, null);
        defer obs.deinit(gpa);
        return obs.writeText(out);
    }
    if (eq(u8, name, "tx")) {
        const action = text(field(args, "action")) orelse return error.ExpectedAction;
        const tag = if (field(args, "tag")) |tag| text(tag) orelse return error.ExpectedTag else "default";
        const message = try scene.tx(gpa, action, tag, diag);
        defer gpa.free(message);
        scene.strict_manifold = true;
        return out.writeAll(message);
    }
    if (eq(u8, name, "export")) {
        const path = text(field(args, "path")) orelse return error.ExpectedPath;
        if (path.len == 0 or std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidPath;
        const part = if (field(args, "part")) |part| text(part) orelse return error.ExpectedPart else null;
        const size = field(args, "size") orelse Value{ .integer = 512 };
        if (size != .integer or size.integer < 128 or size.integer > 2048) return error.InvalidSize;
        const whole = field(args, "scene") orelse Value{ .bool = false };
        if (whole != .bool) return error.ExpectedBooleanScene;
        return exportPart(init, scene, path, part, @intCast(size.integer), whole.bool, diag, out);
    }
    return error.UnknownTool;
}

fn field(value: Value, key: []const u8) ?Value {
    return if (value == .object) value.object.get(key) else null;
}

fn text(value: ?Value) ?[]const u8 {
    const v = value orelse return null;
    return if (v == .string) v.string else null;
}

fn result(out: *Writer, id: Value, body: anytype) Writer.Error!void {
    try send(out, .{ .jsonrpc = "2.0", .id = id, .result = body });
}

fn rpcError(out: *Writer, id: Value, code: i32, message: []const u8) Writer.Error!void {
    try send(out, .{ .jsonrpc = "2.0", .id = id, .@"error" = .{ .code = code, .message = message } });
}

fn send(out: *Writer, envelope: anytype) Writer.Error!void {
    try std.json.Stringify.value(envelope, .{}, out);
    try out.writeByte('\n');
    try out.flush();
}
