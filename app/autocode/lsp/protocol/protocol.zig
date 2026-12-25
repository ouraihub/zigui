//! LSP's UTF-16 coordinates and the small JSON-RPC surface used by the read-only client.
const std = @import("std");
const proc = @import("zigui_proc");
const Allocator = std.mem.Allocator;
pub const Value = std.json.Value;
pub const Position = struct { line: u32, character: u32 };
pub const Range = struct { start: Position, end: Position };
pub const Diagnostic = struct {
    range: Range,
    severity: enum { @"error", warning, information, hint, unknown },
    message: []const u8,
    unnecessary: bool = false,
};
pub const Location = struct { uri: []const u8, position: Position };
pub const Sync = enum { full, reopen };
pub const max_frame_bytes = 2 * 1024 * 1024;
pub const max_uri_bytes = 32 * 1024;
pub const max_diagnostics = 128;
pub const max_configuration_items = 32;
pub const initialize_id = 1;
pub const shutdown_id = 2;
pub const first_request_id = 3;

pub fn get(value: Value, key: []const u8) ?Value {
    return if (value == .object) value.object.get(key) else null;
}

pub fn string(value: ?Value) ?[]const u8 {
    const v = value orelse return null;
    return if (v == .string) v.string else null;
}

pub fn integer(value: ?Value) ?i64 {
    const v = value orelse return null;
    return if (v == .integer) v.integer else null;
}

pub fn position(value: Value) ?Position {
    return .{
        .line = std.math.cast(u32, integer(get(value, "line")) orelse return null) orelse return null,
        .character = std.math.cast(u32, integer(get(value, "character")) orelse return null) orelse return null,
    };
}

pub fn range(value: Value) ?Range {
    const start = position(get(value, "start") orelse return null) orelse return null;
    const end = position(get(value, "end") orelse return null) orelse return null;
    if (end.line < start.line or (end.line == start.line and end.character < start.character)) return null;
    return .{ .start = start, .end = end };
}

/// The JSON scanner has already validated UTF-8; don't cut a codepoint.
pub fn textPrefix(text: []const u8, limit: usize) []const u8 {
    var end = @min(text.len, limit);
    if (end < text.len) while (end != 0 and text[end] & 0xc0 == 0x80) {
        end -= 1;
    };
    return text[0..end];
}

pub fn diagnostic(value: Value) ?Diagnostic {
    const message = string(get(value, "message")) orelse return null;
    // Don't retain an entire server frame for a single message.
    const unnecessary = tagged: {
        const tags = get(value, "tags") orelse break :tagged false;
        if (tags != .array) break :tagged false;
        for (tags.array.items) |tag| if (integer(tag) == 1) break :tagged true;
        break :tagged false;
    };
    return .{
        .range = range(get(value, "range") orelse return null) orelse return null,
        .severity = switch (integer(get(value, "severity")) orelse 0) {
            1 => .@"error",
            2 => .warning,
            3 => .information,
            4 => .hint,
            else => .unknown,
        },
        .message = textPrefix(message, 4096),
        .unnecessary = unnecessary,
    };
}

/// Upper bound for retained locations per response.
pub const max_locations = 128;

/// Decodes valid Location and LocationLink entries in server order. URI bytes
/// borrow the JSON response; copy them before discarding the response arena.
pub fn locations(result: Value, storage: []Location) []Location {
    const out = storage[0..@min(storage.len, max_locations)];
    var count: usize = 0;
    const one = [_]Value{result};
    const candidates: []const Value = if (result == .array) result.array.items else &one;
    for (candidates) |item| {
        if (count == out.len) break;
        if (singleLocation(item)) |loc| {
            out[count] = loc;
            count += 1;
        }
    }
    return out[0..count];
}

fn singleLocation(value: Value) ?Location {
    const target = get(value, "targetUri");
    const uri = string(target orelse get(value, "uri")) orelse return null;
    if (uri.len == 0 or uri.len > max_uri_bytes or std.mem.findScalar(u8, uri, 0) != null) return null;
    const span = range(get(value, if (target != null) "targetSelectionRange" else "range") orelse return null) orelse return null;
    return .{ .uri = uri, .position = span.start };
}

pub fn syncKind(result: Value) !Sync {
    const caps = get(result, "capabilities") orelse return error.InvalidInitializeResult;
    if (caps != .object) return error.InvalidInitializeResult;
    if (get(caps, "positionEncoding")) |encoding| {
        if (!std.mem.eql(u8, string(encoding) orelse "", "utf-16")) return error.UnsupportedPositionEncoding;
    }
    const sync = get(caps, "textDocumentSync") orelse return .reopen;
    // Full replacements are only sent to a server advertising full sync. Reopening works
    // for servers that require incremental ranges; the workbench opens whole snapshots.
    const change = if (sync == .object) get(sync, "change") else sync;
    return if (integer(change) == 1) .full else .reopen;
}

pub fn setting(config: ?Value, key: ?[]const u8, section: ?[]const u8) Value {
    var value = config orelse return .null;
    var path = section orelse return value;
    if (path.len == 0) return value;
    if (key) |prefix| {
        if (std.mem.eql(u8, prefix, path)) return value;
        if (!std.mem.startsWith(u8, path, prefix) or path[prefix.len] != '.') return .null;
        path = path[prefix.len + 1 ..];
    }
    var it = std.mem.splitScalar(u8, path, '.');
    while (it.next()) |part| value = get(value, part) orelse return .null;
    return value;
}

pub fn envelope(bytes: []const u8, allocator: Allocator) !Value {
    // Bound nesting before parsing dynamic values. The scanner also rejects invalid UTF-8.
    var scanner = std.json.Scanner.initCompleteInput(allocator, bytes);
    defer scanner.deinit();
    while (true) {
        switch (try scanner.next()) {
            .end_of_document => break,
            .object_begin, .array_begin => if (scanner.stackHeight() > 64) return error.JsonTooDeep,
            else => {},
        }
    }
    const msg = try std.json.parseFromSliceLeaky(Value, allocator, bytes, .{});
    if (!std.mem.eql(u8, string(get(msg, "jsonrpc")) orelse "", "2.0")) return error.InvalidJsonRpc;
    return msg;
}

pub fn write(writer: *std.Io.Writer, scratch: []u8, value: anytype) !void {
    var body: std.Io.Writer = .fixed(scratch);
    std.json.Stringify.value(value, .{}, &body) catch return error.BodyTooLong;
    try proc.writeStdio(writer, body.buffered());
    try writer.flush();
}

pub fn request(writer: *std.Io.Writer, scratch: []u8, id: i64, method: []const u8, params: anytype) !void {
    try write(writer, scratch, .{ .jsonrpc = "2.0", .id = id, .method = method, .params = params });
}

pub fn notify(writer: *std.Io.Writer, scratch: []u8, method: []const u8, params: anytype) !void {
    try write(writer, scratch, .{ .jsonrpc = "2.0", .method = method, .params = params });
}

pub fn initialize(writer: *std.Io.Writer, scratch: []u8, root_uri: []const u8, options: ?Value) !void {
    const text_formats = [_][]const u8{ "plaintext", "markdown" };
    try request(writer, scratch, initialize_id, "initialize", .{
        .processId = null,
        .rootUri = root_uri,
        .initializationOptions = options,
        .capabilities = .{
            .general = .{ .positionEncodings = [_][]const u8{"utf-16"} },
            .workspace = .{ .configuration = true, .diagnostics = .{ .refreshSupport = true } },
            .textDocument = .{
                .publishDiagnostics = .{ .versionSupport = true, .tagSupport = .{ .valueSet = [_]u32{1} } },
                .definition = .{ .linkSupport = true },
                .hover = .{ .contentFormat = text_formats },
                .signatureHelp = .{ .signatureInformation = .{ .documentationFormat = text_formats } },
                .completion = .{ .completionItem = .{ .snippetSupport = false, .documentationFormat = text_formats } },
                // Zig serializes an untyped .{} as an empty tuple (JSON []), not an object.
                .documentHighlight = Value{ .object = .{} },
                .linkedEditingRange = Value{ .object = .{} },
                .foldingRange = .{ .lineFoldingOnly = true },
                .documentSymbol = .{ .hierarchicalDocumentSymbolSupport = true },
                .diagnostic = .{ .relatedDocumentSupport = false },
                .semanticTokens = .{
                    .requests = .{ .full = true },
                    .tokenTypes = @import("../document/features.zig").token_types,
                    .tokenModifiers = [0][]const u8{},
                    .formats = [_][]const u8{"relative"},
                },
            },
        },
    });
}

pub fn closeDocument(writer: *std.Io.Writer, scratch: []u8, uri: []const u8) !void {
    try notify(writer, scratch, "textDocument/didClose", .{ .textDocument = .{ .uri = uri } });
}

pub fn publishDocument(writer: *std.Io.Writer, scratch: []u8, replace: bool, uri: []const u8, language_id: []const u8, version: i32, text: []const u8) !void {
    if (replace) {
        try notify(writer, scratch, "textDocument/didChange", .{
            .textDocument = .{ .uri = uri, .version = version },
            .contentChanges = [_]struct { text: []const u8 }{.{ .text = text }},
        });
    } else try notify(writer, scratch, "textDocument/didOpen", .{
        .textDocument = .{ .uri = uri, .version = version, .languageId = language_id, .text = text },
    });
}

/// A bounded reply assembled by the reader and drained on the sole writer thread.
pub const Reply = struct {
    arena: std.heap.ArenaAllocator,
    id: Value,
    sections: ?[]const ?[]const u8 = null,
    code: i32 = -32601,
    acknowledged: bool = false,

    pub fn init(gpa: Allocator, id: Value, method: []const u8, params: ?Value) !Reply {
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const owned_id: Value = switch (id) {
            .integer, .null => id,
            .string => |bytes| if (bytes.len <= 512) .{ .string = try a.dupe(u8, bytes) } else return error.InvalidRpcId,
            else => return error.InvalidRpcId,
        };
        var reply: Reply = .{ .arena = arena, .id = owned_id };
        if (std.mem.eql(u8, method, "workspace/diagnostic/refresh")) {
            reply.acknowledged = true;
            return reply;
        }
        if (!std.mem.eql(u8, method, "workspace/configuration")) return reply;
        reply.code = -32602;
        const items = get(params orelse return reply, "items") orelse return reply;
        if (items != .array or items.array.items.len > max_configuration_items) return reply;
        reply.sections = try copySections(a, items.array.items);
        reply.arena = arena;
        return reply;
    }

    fn copySections(a: Allocator, items: []const Value) !?[]const ?[]const u8 {
        const sections = try a.alloc(?[]const u8, items.len);
        for (items, sections) |item, *section| {
            if (item != .object) return null;
            section.* = if (get(item, "section")) |field| blk: {
                if (field == .null) break :blk null;
                const bytes = string(field) orelse return null;
                if (bytes.len > 256) return null;
                break :blk try a.dupe(u8, bytes);
            } else null;
        }
        return sections;
    }

    pub fn send(self: Reply, writer: *std.Io.Writer, scratch: []u8, config: ?Value, key: ?[]const u8) !void {
        if (self.acknowledged) return write(writer, scratch, .{ .jsonrpc = "2.0", .id = self.id, .result = null });
        var code = self.code;
        if (self.sections) |sections| {
            var values: [max_configuration_items]Value = undefined;
            for (sections, values[0..sections.len]) |section, *result| result.* = setting(config, key, section);
            if (write(writer, scratch, .{ .jsonrpc = "2.0", .id = self.id, .result = values[0..sections.len] })) |_| {
                return;
            } else |err| switch (err) {
                error.BodyTooLong => code = -32603,
                else => return err,
            }
        }
        try write(writer, scratch, .{ .jsonrpc = "2.0", .id = self.id, .@"error" = .{
            .code = code,
            .message = switch (code) {
                -32601 => "Method not supported",
                -32602 => "Invalid configuration request",
                else => "Configuration response exceeds the frame limit",
            },
        } });
    }
};

test "initialize sends object capabilities accepted by strict servers" {
    const t = std.testing;
    var bytes: [4096]u8 = undefined;
    var scratch: [4096]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&bytes);
    try initialize(&writer, &scratch, "file:///C:/project", null);
    var reader: std.Io.Reader = .fixed(writer.buffered());
    var frames = proc.StdioReader.init(&reader, &scratch);
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const message = try envelope((try frames.next()).?, arena.allocator());
    const capabilities = get(get(message, "params").?, "capabilities").?;
    const document = get(capabilities, "textDocument").?;
    try t.expect(get(document, "documentHighlight").? == .object);
    try t.expect(get(document, "linkedEditingRange").? == .object);
    const tags = get(get(document, "publishDiagnostics").?, "tagSupport").?;
    const values = get(tags, "valueSet").?;
    try t.expect(values == .array);
    try t.expectEqual(@as(?i64, 1), integer(values.array.items[0]));
}

test "diagnostic fade requires the numeric Unnecessary tag" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const prefix = "{\"message\":\"unused binding\",\"severity\":4,\"range\":{\"start\":{\"line\":0,\"character\":1},\"end\":{\"line\":0,\"character\":4}}";
    for ([_][]const u8{ "}", ",\"tags\":[2,\"1\",1.0]}", ",\"tags\":1}" }) |suffix| {
        const json = try std.mem.concat(arena.allocator(), u8, &.{ prefix, suffix });
        try t.expect(!diagnostic(try std.json.parseFromSliceLeaky(Value, arena.allocator(), json, .{})).?.unnecessary);
    }
    const tagged = try std.json.parseFromSliceLeaky(Value, arena.allocator(), prefix ++ ",\"tags\":[2,1]}", .{});
    try t.expect(diagnostic(tagged).?.unnecessary);
}

test "definition null, location, arrays, and a link's selection range" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const plain = "{\"uri\":\"file:///plain.zig\",\"range\":{\"start\":{\"line\":1,\"character\":4},\"end\":{\"line\":1,\"character\":5}}}";
    const link = "{\"targetUri\":\"file:///link.zig\",\"targetRange\":{\"start\":{\"line\":2,\"character\":0}},\"targetSelectionRange\":{\"start\":{\"line\":5,\"character\":9},\"end\":{\"line\":5,\"character\":10}}}";
    var storage: [2]Location = undefined;
    const one = locations(try std.json.parseFromSliceLeaky(Value, a, plain, .{}), &storage);
    try t.expectEqual(@as(usize, 1), one.len);
    try t.expectEqualStrings("file:///plain.zig", one[0].uri);
    try t.expectEqual(Position{ .line = 1, .character = 4 }, one[0].position);
    const decoded = locations(try std.json.parseFromSliceLeaky(Value, a, "[null," ++ link ++ "," ++ plain ++ "," ++ link ++ "]", .{}), &storage);
    try t.expectEqual(@as(usize, 2), decoded.len);
    try t.expectEqualStrings("file:///link.zig", decoded[0].uri);
    try t.expectEqual(Position{ .line = 5, .character = 9 }, decoded[0].position);
    try t.expectEqualStrings("file:///plain.zig", decoded[1].uri);
    try t.expectEqual(@as(usize, 0), locations(.null, &storage).len);
    try t.expectEqual(null, position(try std.json.parseFromSliceLeaky(Value, a, "{\"line\":-1,\"character\":0}", .{})));
}

test "configuration is server-scoped and initialize refuses another coordinate encoding" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const config = try std.json.parseFromSliceLeaky(Value, a, "{\"child\":{\"on\":true}}", .{});
    try t.expect(setting(config, "server", "server.child.on").bool);
    try t.expect(setting(config, "server", "server") == .object);
    try t.expect(setting(config, "server", "serverless") == .null);
    try t.expect(setting(config, "server", "server.child.missing") == .null);
    const ordinary = try std.json.parseFromSliceLeaky(Value, a, "{\"capabilities\":{\"textDocumentSync\":{\"change\":1}}}", .{});
    try t.expectEqual(Sync.full, try syncKind(ordinary));
    const unsupported = try std.json.parseFromSliceLeaky(Value, a, "{\"capabilities\":{\"positionEncoding\":\"utf-8\"}}", .{});
    try t.expectError(error.UnsupportedPositionEncoding, syncKind(unsupported));
    try t.expectError(error.InvalidJsonRpc, envelope("{\"jsonrpc\":\"1.0\"}", a));
}

test "server configuration replies preserve string IDs and ordered nulls" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const input = try envelope("{\"jsonrpc\":\"2.0\",\"id\":\"settings\",\"params\":{\"items\":[{\"section\":\"zig.on\"},{\"section\":\"other\"},{}]}}", a);
    const config = try std.json.parseFromSliceLeaky(Value, a, "{\"on\":true}", .{});
    var reply = try Reply.init(t.allocator, get(input, "id").?, "workspace/configuration", get(input, "params"));
    defer reply.arena.deinit();
    var scratch: [512]u8 = undefined;
    var output: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&output);
    try reply.send(&writer, &scratch, config, "zig");
    var input_reader: std.Io.Reader = .fixed(writer.buffered());
    var frames = proc.StdioReader.init(&input_reader, &scratch);
    const response = try envelope((try frames.next()).?, a);
    try t.expectEqualStrings("settings", string(get(response, "id")).?);
    const values = get(response, "result").?.array.items;
    try t.expectEqual(@as(usize, 3), values.len);
    try t.expect(values[0].bool);
    try t.expect(values[1] == .null);
    try t.expect(values[2].object.get("on").?.bool);
}

test "untrusted JSON nesting and output size are bounded" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const open: [65]u8 = @splat('[');
    const close: [65]u8 = @splat(']');
    try t.expectError(error.JsonTooDeep, envelope(&(open ++ close), arena.allocator()));
    var scratch: [8]u8 = undefined;
    var output: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&output);
    try t.expectError(error.BodyTooLong, notify(&writer, &scratch, "long method", null));
    try t.expectEqual(@as(usize, 0), writer.buffered().len);
}

test "document sync emits ordered open, full replacement, and close frames" {
    const t = std.testing;
    var scratch: [512]u8 = undefined;
    var output: [1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&output);
    const uri = "file:///a.zig";
    try publishDocument(&writer, &scratch, false, uri, "zig", 1, "// 🚀\n");
    try publishDocument(&writer, &scratch, true, uri, "zig", 2, "// updated\n");
    try closeDocument(&writer, &scratch, uri);
    var reader: std.Io.Reader = .fixed(writer.buffered());
    var frames = proc.StdioReader.init(&reader, &scratch);
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const open = try envelope((try frames.next()).?, a);
    try t.expectEqualStrings("textDocument/didOpen", string(get(open, "method")).?);
    const document = get(get(open, "params").?, "textDocument").?;
    try t.expectEqualStrings("// 🚀\n", string(get(document, "text")).?);
    const change = try envelope((try frames.next()).?, a);
    try t.expectEqualStrings("textDocument/didChange", string(get(change, "method")).?);
    const changes = get(get(change, "params").?, "contentChanges").?.array.items;
    try t.expectEqualStrings("// updated\n", string(get(changes[0], "text")).?);
    const close = try envelope((try frames.next()).?, a);
    try t.expectEqualStrings("textDocument/didClose", string(get(close, "method")).?);
    try t.expectEqual(null, try frames.next());
}
