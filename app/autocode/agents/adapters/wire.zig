//! Common JSONL I/O. Adapters own protocol ordering; the worker owns borrowed pipes.
const std = @import("std");
const proc = @import("zigui_proc");
const events = @import("autocode_agent_events");
const Allocator = std.mem.Allocator;
pub const Outcome = events.Outcome;
pub const Value = std.json.Value;
pub const line_limit = 1024 * 1024;

pub const Link = struct {
    gpa: Allocator,
    reader: *proc.JsonlReader,
    writer: *std.Io.Writer,
    sink: Sink,
    tools: *Tools,

    pub const Sink = struct {
        ptr: *anyopaque,
        emit: *const fn (*anyopaque, events.Event) anyerror!void,
        permission: *const fn (*anyopaque, []const u8, ?u32) anyerror!bool,
    };

    pub fn send(link: Link, value: anytype) !void {
        try proc.writeJsonl(link.writer, value);
        try link.writer.flush();
    }

    pub fn emit(link: Link, value: events.Event) !void {
        try link.sink.emit(link.sink.ptr, value);
    }

    /// Standalone display deltas only; do not inspect snapshots or opaque reasoning.
    pub fn assistantDelta(link: Link, event: Value) !void {
        const kind = get(event, "type");
        if (eq(kind, "text_delta")) {
            try link.emit(.{ .text_delta = text(event, "delta") orelse return error.Protocol });
        } else if (eq(kind, "thinking_delta")) {
            if (text(event, "delta")) |delta| if (delta.len != 0) try link.emit(.{ .thought_delta = delta });
        } else if (eq(kind, "thinking_end")) {
            try link.emit(.text_boundary);
        }
    }

    pub fn permission(link: Link, summary: []const u8) !bool {
        return link.permissionTimeout(summary, null);
    }

    pub fn permissionTimeout(link: Link, summary: []const u8, millis: ?u32) !bool {
        return link.sink.permission(link.sink.ptr, summary, millis);
    }

    pub fn next(link: Link) !std.json.Parsed(Value) {
        while (try link.reader.next()) |frame| {
            if (std.mem.trim(u8, frame, " \t\r").len == 0) continue;
            return link.parse(frame);
        }
        return error.UnexpectedEof;
    }

    pub fn parse(link: Link, bytes: []const u8) !std.json.Parsed(Value) {
        // Adapters may retain this parsed frame while the reader reuses its backing buffer.
        return std.json.parseFromSlice(Value, link.gpa, bytes, .{ .allocate = .alloc_always });
    }

    pub fn tool(link: Link, frame: Value, started: bool) !void {
        const id = text(frame, "toolCallId") orelse return error.Protocol;
        var buffer: [4096]u8 = undefined;
        const detail = if (started) jsonPreview(&buffer, get(frame, "args")) else contentPreview(&buffer, get(get(frame, "result"), "content"));
        try link.toolEvent(id, if (started) text(frame, "toolName") orelse "Tool" else null, yes(get(frame, "isError")), detail);
    }

    pub fn toolEvent(link: Link, id: []const u8, label: ?[]const u8, failed: bool, detail: []const u8) !void {
        if (id.len == 0 or id.len > 512) return error.Protocol;
        const existing = link.tools.active.get(id);
        if (label) |name| {
            if (existing != null) return;
            if (link.tools.active.count() >= 512 or link.tools.last_id == 4096) return error.LimitExceeded;
            const owned = try link.gpa.dupe(u8, id);
            errdefer link.gpa.free(owned);
            link.tools.last_id += 1;
            try link.tools.active.put(link.gpa, owned, link.tools.last_id);
            errdefer _ = link.tools.active.remove(owned);
            const trimmed = boundedText(std.mem.trim(u8, name, " \t\r\n"), 512);
            try link.emit(.{ .tool_started = .{ .id = link.tools.last_id, .label = if (trimmed.len == 0) "Tool" else trimmed, .input = detail } });
        } else if (existing) |number| {
            const removed = link.tools.active.fetchRemove(id).?;
            defer link.gpa.free(removed.key);
            try link.emit(.{ .tool_finished = .{ .id = number, .failed = failed, .output = detail } });
        }
    }
};

/// Bounded, display-only preview. Never pass it to diagnostics.
pub fn jsonPreview(buffer: []u8, value: Value) []const u8 {
    if (value == .null) return "";
    if (value == .string) return boundedText(value.string, buffer.len);
    const suffix = "…";
    var writer = std.Io.Writer.fixed(buffer[0 .. buffer.len - suffix.len]);
    std.json.Stringify.value(value, .{ .whitespace = .indent_2 }, &writer) catch {
        var end = writer.buffered().len;
        // The writer may have stopped partway through a UTF-8 code point.
        while (!std.unicode.utf8ValidateSlice(buffer[0..end])) end -= 1;
        @memcpy(buffer[end..][0..suffix.len], suffix);
        return buffer[0 .. end + suffix.len];
    };
    return writer.buffered();
}

fn contentPreview(buffer: []u8, content: Value) []const u8 {
    if (content != .array) return "";
    var len: usize = 0;
    for (content.array.items) |block| {
        if (!eq(get(block, "type"), "text")) continue;
        const value = text(block, "text") orelse continue;
        if (value.len == 0 or len == buffer.len) continue;
        if (len != 0) {
            buffer[len] = '\n';
            len += 1;
        }
        const part = boundedText(value, buffer.len - len);
        @memcpy(buffer[len..][0..part.len], part);
        len += part.len;
        if (part.len != value.len) break;
    }
    return buffer[0..len];
}

pub const Tools = struct {
    active: std.StringHashMapUnmanaged(u64) = .empty,
    last_id: u64 = 0,

    pub fn deinit(tools: *Tools, gpa: Allocator) void {
        var keys = tools.active.keyIterator();
        while (keys.next()) |key| gpa.free(key.*);
        tools.active.deinit(gpa);
    }
};

pub fn get(value: Value, key: []const u8) Value {
    return if (value == .object) value.object.get(key) orelse .null else .null;
}

pub fn str(value: Value) ?[]const u8 {
    return if (value == .string) value.string else null;
}

pub fn text(value: Value, key: []const u8) ?[]const u8 {
    return str(get(value, key));
}

pub fn eq(value: Value, expected: []const u8) bool {
    return std.mem.eql(u8, str(value) orelse return false, expected);
}

pub fn yes(value: Value) bool {
    return value == .bool and value.bool;
}

pub fn uint(value: Value) ?u64 {
    if (value != .integer or value.integer < 0) return null;
    return @intCast(value.integer);
}

pub fn nativeId(value: Value, key: []const u8) ?[]const u8 {
    const id = text(value, key) orelse return null;
    if (id.len == 0 or id.len > 512 or std.mem.indexOfScalar(u8, id, 0) != null) return null;
    return id;
}

pub fn boundedText(value: []const u8, limit: usize) []const u8 {
    var end = @min(value.len, limit);
    while (end < value.len and value[end] & 0xc0 == 0x80) end -= 1;
    return value[0..end];
}

pub fn dialogSummary(gpa: Allocator, title: []const u8, message: []const u8) ![]u8 {
    const heading = if (title.len == 0) "Tool" else title;
    return std.mem.concat(gpa, u8, &.{ boundedText(heading, 512), if (message.len == 0) "" else "\n", boundedText(message, 1536) });
}
