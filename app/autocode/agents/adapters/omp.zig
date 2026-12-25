//! OMP JSONL protocol v2 (`--mode rpc-ui`). Prompt results can precede session quiescence.
const std = @import("std");
const wire = @import("wire.zig");
const events = @import("autocode_agent_events");
const get = wire.get;
const eq = wire.eq;
const text = wire.text;

const max_frame_bytes = 64 * 1024 * 1024;
const max_chunks = 65_536;

pub fn run(link: wire.Link, prompt: []const u8, model: ?events.ModelChoice, native: bool, effort: ?events.Effort) !wire.Outcome {
    try ready(link, false);
    try acknowledge(link, .{ .type = "negotiate_protocol", .id = "1", .protocolVersion = 2 });
    try acknowledge(link, .{ .type = "set_event_filter", .id = "2", .events = null, .messageUpdates = "delta" });
    try acknowledge(link, .{ .type = "set_ask_dialog", .id = "3", .enabled = true });
    configure(link, model, native, effort) catch |err| {
        return if (model != null or effort != null) error.SelectionFailed else err;
    };

    const prompt_id = "5";
    try link.send(.{ .type = "prompt", .id = prompt_id, .message = prompt });
    try link.emit(.{ .progress = .awaiting_reply });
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
        } else if (eq(kind, "auto_retry_start")) {
            const attempt = wire.uint(get(frame, "attempt")) orelse continue;
            const max_attempts = wire.uint(get(frame, "maxAttempts")) orelse continue;
            const delay_ms = wire.uint(get(frame, "delayMs")) orelse continue;
            if (attempt == 0 or attempt > max_attempts) continue;
            try link.emit(.{ .progress = .{ .retrying = .{
                .attempt = attempt,
                .max_attempts = max_attempts,
                .delay_ms = delay_ms,
                .reason = retryReason(text(frame, "errorMessage") orelse ""),
            } } });
        } else if (eq(kind, "auto_retry_end")) {
            try link.emit(.{ .progress = .awaiting_reply });
        } else if (eq(kind, "message_update")) {
            try link.assistantDelta(get(frame, "assistantMessageEvent"));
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

fn retryReason(message: []const u8) @FieldType(events.Progress.Retry, "reason") {
    const contains = std.ascii.findIgnoreCase;
    if (contains(message, "overload") != null) return .overloaded;
    if (contains(message, "rate limit") != null or contains(message, "rate_limit") != null) return .rate_limited;
    if (contains(message, "timed out") != null or contains(message, "timeout") != null) return .timeout;
    return .unknown;
}

fn configure(link: wire.Link, model: ?events.ModelChoice, native: bool, effort: ?events.Effort) !void {
    if (native) if (model) |choice| {
        try acknowledge(link, .{ .type = "set_model", .id = "model", .provider = choice.provider.?, .modelId = choice.id });
    };
    if (effort) |level| try acknowledge(link, .{ .type = "set_thinking_level", .id = "effort", .level = @tagName(level) });
    const state = try request(link, .{ .type = "get_state", .id = "4" }, false);
    defer state.deinit();
    const data = get(state.value, "data");
    if (wire.nativeId(data, "sessionId")) |native_id| try link.emit(.{ .native_id = native_id });
    if (model) |choice| {
        const actual = get(data, "model");
        if (!eq(get(actual, "provider"), choice.provider.?) or !eq(get(actual, "id"), choice.id)) return error.Protocol;
    }
    if (effort) |level| {
        const actual = text(data, "thinkingLevel") orelse return error.Protocol;
        if (!std.mem.eql(u8, actual, @tagName(level))) return error.Protocol;
    }
}

pub fn discover(link: wire.Link, arena: std.mem.Allocator) ![]const events.Model {
    try ready(link, true);
    const negotiated = try request(link, .{ .type = "negotiate_protocol", .id = "1", .protocolVersion = 2 }, true);
    negotiated.deinit();
    const reply = try request(link, .{ .type = "get_available_models", .id = "2" }, true);
    defer reply.deinit();
    const models = get(get(reply.value, "data"), "models");
    if (models != .array) return error.Protocol;
    const rows = try arena.alloc(events.Model, @min(models.array.items.len, 1024));
    var len: usize = 0;
    for (models.array.items[0..rows.len]) |model| {
        const id = field(model, "id") orelse continue;
        const provider = field(model, "provider") orelse continue;
        for (rows[0..len]) |row| {
            if (std.mem.eql(u8, row.provider, provider) and std.mem.eql(u8, row.id, id)) break;
        } else {
            rows[len] = try catalogRow(arena, model, id, provider);
            len += 1;
        }
    }
    return rows[0..len];
}

fn catalogRow(arena: std.mem.Allocator, model: wire.Value, id: []const u8, provider: []const u8) !events.Model {
    const label = field(model, "name") orelse id;
    const levels = get(get(model, "thinking"), "efforts");
    var efforts: u8 = 0;
    if (wire.yes(get(model, "reasoning")) and levels == .array) {
        for (levels.array.items[0..@min(levels.array.items.len, 32)]) |item| {
            const name = wire.str(item) orelse continue;
            const level = std.meta.stringToEnum(events.Effort, name) orelse continue;
            efforts |= @as(u8, 1) << @backingInt(level);
        }
        if (efforts != 0) efforts |= 1; // OMP exposes off independently of thinking.efforts.
    }
    return .{
        .id = try arena.dupe(u8, id),
        .provider = try arena.dupe(u8, provider),
        .label = try arena.dupe(u8, label),
        .efforts = efforts,
    };
}

fn field(model: wire.Value, key: []const u8) ?[]const u8 {
    const value = text(model, key) orelse return null;
    if (value.len == 0 or value.len > 512 or std.mem.indexOfScalar(u8, value, 0) != null) return null;
    return value;
}

fn ready(link: wire.Link, discovery: bool) !void {
    while (true) {
        const parsed = try nextFrame(link);
        defer parsed.deinit();
        const kind = get(parsed.value, "type");
        if (eq(kind, "ready")) {
            if (wire.uint(get(parsed.value, "protocolVersion")) == 2) return;
            const versions = get(parsed.value, "supportedProtocolVersions");
            if (versions != .array) return error.Protocol;
            for (versions.array.items) |version| {
                if (wire.uint(version) == 2) return;
            }
            return error.Protocol;
        }
        if (eq(kind, "extension_ui_request")) {
            if (discovery) return error.Protocol;
            try dialog(link, parsed.value);
        }
    }
}

fn acknowledge(link: wire.Link, command: anytype) !void {
    const reply = try request(link, command, false);
    reply.deinit();
}

fn request(link: wire.Link, command: anytype, discovery: bool) !std.json.Parsed(wire.Value) {
    try link.send(command);
    while (true) {
        const parsed = try nextFrame(link);
        var matched = false;
        defer if (!matched) parsed.deinit();
        const frame = parsed.value;
        const kind = get(frame, "type");
        if (eq(kind, "response") and try matchesResponse(frame, command.id, command.type)) {
            if (comptime @hasField(@TypeOf(command), "protocolVersion")) {
                if (wire.uint(get(get(frame, "data"), "protocolVersion")) != command.protocolVersion) return error.Protocol;
            }
            matched = true;
            return parsed;
        }
        if (eq(kind, "extension_ui_request")) {
            if (discovery) return error.Protocol;
            try dialog(link, frame);
        }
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

// Only project one-shot decisions into our binary approval card. Never pick a grant.
fn approveOnce(frame: wire.Value) ?[]const u8 {
    const options = get(frame, "options");
    if (options != .array) return null;
    const marker = get(frame, "approval");
    const marked = wire.yes(marker);
    if (!marked and (marker != .null or options.array.items.len != 2)) return null;
    var allow: ?[]const u8 = null;
    var deny = false;
    for (options.array.items) |item| {
        const label = wire.str(item) orelse return null;
        if (eq(item, "Approve") or (marked and eq(item, "Approve Once"))) {
            if (allow != null) return null;
            allow = label;
        } else if (eq(item, "Deny")) {
            if (deny) return null;
            deny = true;
        }
    }
    return if (deny) allow else null;
}

fn dialog(link: wire.Link, frame: wire.Value) !void {
    const method = get(frame, "method");
    const confirm = eq(method, "confirm");
    const select = eq(method, "select");
    if (!confirm and !select and !eq(method, "input") and !eq(method, "editor") and
        !eq(method, "ask") and !eq(method, "form")) return; // One-way UI notifications need no reply.

    const id = text(frame, "id") orelse return error.Protocol;
    if (id.len == 0) return error.Protocol;
    const allow = if (select) approveOnce(frame) else null;
    if (confirm or allow != null) {
        const title = text(frame, "title") orelse "OMP";
        const message = text(frame, "message") orelse "";
        const summary = try wire.dialogSummary(link.gpa, title, message);
        defer link.gpa.free(summary);
        const timeout = if (wire.uint(get(frame, "timeout"))) |ms| std.math.cast(u32, ms) else null;
        const allowed = try link.permissionTimeout(summary, timeout);
        if (confirm) {
            try link.send(.{ .type = "extension_ui_response", .id = id, .confirmed = allowed });
        } else {
            try link.send(.{ .type = "extension_ui_response", .id = id, .value = if (allowed) allow.? else "Deny" });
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
