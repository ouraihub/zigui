//! OMP JSONL protocol v2 (`--mode rpc-ui`). Prompt results can precede session quiescence.
const std = @import("std");
const wire = @import("wire.zig");
const get = wire.get;
const eq = wire.eq;
const text = wire.text;

const max_frame_bytes = 64 * 1024 * 1024;
const max_chunks = 65_536;

pub fn run(link: wire.Link, _: []const u8, prompt: []const u8) !wire.Outcome {
    while (true) {
        const parsed = try nextFrame(link);
        defer parsed.deinit();
        const kind = get(parsed.value, "type");
        if (eq(kind, "ready")) {
            const versions = get(parsed.value, "supportedProtocolVersions");
            if (wire.uint(get(parsed.value, "protocolVersion")) == 2) break;
            if (versions != .array) return error.Protocol;
            for (versions.array.items) |version| {
                if (wire.uint(version) == 2) break;
            } else return error.Protocol;
            break;
        }
        if (eq(kind, "extension_ui_request")) try dialog(link, parsed.value);
    }

    try request(link, .{ .type = "negotiate_protocol", .id = "1", .protocolVersion = 2 });
    try request(link, .{ .type = "set_event_filter", .id = "2", .events = null, .messageUpdates = "delta" });
    try request(link, .{ .type = "set_ask_dialog", .id = "3", .enabled = true });
    try request(link, .{ .type = "get_state", .id = "4" });

    const prompt_id = "5";
    try link.send(.{ .type = "prompt", .id = prompt_id, .message = prompt });
    var yielded = false;
    while (true) {
        const parsed = try nextFrame(link);
        defer parsed.deinit();
        const frame = parsed.value;
        const kind = get(frame, "type");
        if (eq(kind, "response")) {
            if (try matchesResponse(frame, prompt_id, "prompt")) {
                if (isFalse(get(get(frame, "data"), "agentInvoked"))) return .completed;
            }
        } else if (eq(kind, "prompt_result")) {
            if (!eq(get(frame, "id"), prompt_id)) continue;
            const status = get(frame, "status");
            if (eq(status, "aborted")) return .canceled;
            if (eq(status, "error")) return .failed;
            if (!eq(status, "completed")) return error.Protocol;
            if (wire.yes(get(frame, "sessionSettled")) or isFalse(get(frame, "agentInvoked"))) return .completed;
            yielded = true;
        } else if (eq(kind, "session_settled")) {
            if (yielded) return .completed;
        } else if (eq(kind, "message_update")) {
            const event = get(frame, "assistantMessageEvent");
            if (eq(get(event, "type"), "text_delta")) {
                try link.emit(.{ .text_delta = text(event, "delta") orelse return error.Protocol });
            }
        } else if (eq(kind, "message_end")) {
            // The stream already delivered the text. Only close the assistant card.
            if (eq(get(get(frame, "message"), "role"), "assistant")) try link.emit(.text_boundary);
        } else if (eq(kind, "command_output")) {
            if (text(frame, "text")) |output| try link.emit(.{ .text_delta = output });
        } else if (eq(kind, "tool_execution_start")) {
            try link.tool(frame, true);
        } else if (eq(kind, "tool_execution_end")) {
            try link.tool(frame, false);
        } else if (eq(kind, "extension_ui_request")) {
            try dialog(link, frame);
        }
    }
}

fn request(link: wire.Link, command: anytype) !void {
    try link.send(command);
    while (true) {
        const parsed = try nextFrame(link);
        defer parsed.deinit();
        const frame = parsed.value;
        const kind = get(frame, "type");
        if (eq(kind, "response") and try matchesResponse(frame, command.id, command.type)) {
            if (comptime @hasField(@TypeOf(command), "protocolVersion")) {
                if (wire.uint(get(get(frame, "data"), "protocolVersion")) != command.protocolVersion) return error.Protocol;
            }
            return;
        }
        if (eq(kind, "extension_ui_request")) try dialog(link, frame);
    }
}

fn matchesResponse(frame: wire.Value, id: []const u8, command: []const u8) !bool {
    if (!eq(get(frame, "id"), id)) return false;
    if (!eq(get(frame, "command"), command) or !wire.yes(get(frame, "success"))) return error.Protocol;
    return true;
}

fn isFalse(value: wire.Value) bool {
    return value == .bool and !value.bool;
}

fn approvalOptions(options: wire.Value) bool {
    if (options != .array or options.array.items.len != 2) return false;
    const first, const second = .{ options.array.items[0], options.array.items[1] };
    return (eq(first, "Approve") and eq(second, "Deny")) or (eq(first, "Deny") and eq(second, "Approve"));
}

fn dialog(link: wire.Link, frame: wire.Value) !void {
    const method = get(frame, "method");
    const confirm = eq(method, "confirm");
    const select = eq(method, "select");
    if (!confirm and !select and !eq(method, "input") and !eq(method, "editor") and
        !eq(method, "ask") and !eq(method, "form")) return; // One-way UI notifications need no reply.

    const id = text(frame, "id") orelse return error.Protocol;
    if (id.len == 0) return error.Protocol;
    if (confirm or (select and approvalOptions(get(frame, "options")))) {
        const title = text(frame, "title") orelse "OMP";
        const message = text(frame, "message") orelse "";
        const summary = try wire.dialogSummary(link.gpa, title, message);
        defer link.gpa.free(summary);
        const timeout = if (wire.uint(get(frame, "timeout"))) |ms| std.math.cast(u32, ms) else null;
        const allowed = try link.permissionTimeout(summary, timeout);
        if (confirm) {
            try link.send(.{ .type = "extension_ui_response", .id = id, .confirmed = allowed });
        } else {
            try link.send(.{ .type = "extension_ui_response", .id = id, .value = if (allowed) "Approve" else "Deny" });
        }
    } else {
        try link.send(.{ .type = "extension_ui_response", .id = id, .cancelled = true });
    }
}

fn nextFrame(link: wire.Link) !std.json.Parsed(wire.Value) {
    const first = try link.next();
    if (!eq(get(first.value, "type"), "rpc_chunk")) {
        errdefer first.deinit();
        try validateFrame(first.value);
        return first;
    }
    defer first.deinit();

    const chunk = try Chunk.parse(first.value);
    if (chunk.index != 0) return error.Protocol;
    const bytes = try link.gpa.alloc(u8, chunk.length);
    defer link.gpa.free(bytes);
    var written = try decodeChunk(bytes, chunk.data);
    for (1..chunk.count) |index| {
        const parsed = link.next() catch |err| switch (err) {
            error.UnexpectedEof => return error.Protocol,
            else => return err,
        };
        defer parsed.deinit();
        const next = try Chunk.parse(parsed.value);
        if (next.index != index or next.count != chunk.count or next.length != chunk.length or
            !std.mem.eql(u8, next.id, chunk.id)) return error.Protocol;
        written += try decodeChunk(bytes[written..], next.data);
    }
    if (written != bytes.len) return error.Protocol;
    const parsed = try link.parse(bytes);
    errdefer parsed.deinit();
    if (eq(get(parsed.value, "type"), "rpc_chunk")) return error.Protocol;
    try validateFrame(parsed.value);
    return parsed;
}

const Chunk = struct {
    id: []const u8,
    index: u64,
    count: usize,
    length: usize,
    data: []const u8,

    fn parse(frame: wire.Value) !Chunk {
        if (!eq(get(frame, "type"), "rpc_chunk")) return error.Protocol;
        const id = text(frame, "chunkId") orelse return error.Protocol;
        const index = wire.uint(get(frame, "index")) orelse return error.Protocol;
        const count = wire.uint(get(frame, "count")) orelse return error.Protocol;
        const length = wire.uint(get(frame, "byteLength")) orelse return error.Protocol;
        const data = text(frame, "data") orelse return error.Protocol;
        if (id.len == 0 or data.len == 0 or count == 0 or count > max_chunks or index >= count or
            length < count or length > max_frame_bytes) return error.Protocol;
        return .{ .id = id, .index = index, .count = @intCast(count), .length = @intCast(length), .data = data };
    }
};

fn decodeChunk(dest: []u8, data: []const u8) !usize {
    const decoder = std.base64.standard.Decoder;
    const size = decoder.calcSizeForSlice(data) catch return error.Protocol;
    if (size > dest.len) return error.Protocol;
    decoder.decode(dest[0..size], data) catch return error.Protocol;
    return size;
}

fn validateFrame(frame: wire.Value) !void {
    if (frame != .object or eq(get(frame, "type"), "rpc_frame_error")) return error.Protocol;
}
