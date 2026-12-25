//! DSH ACP over JSONL. This client does not expose filesystem or terminal methods.
const std = @import("std");
const wire = @import("wire.zig");
const get = wire.get;
const eq = wire.eq;
const text = wire.text;

const protocol_version = 1;
const empty_object: std.json.Value = .{ .object = .empty };
const Phase = enum(u64) { initialize = 1, new_session = 2, prompt = 3 };

pub fn run(link: wire.Link, cwd: []const u8, prompt: []const u8) !wire.Outcome {
    try request(link, .initialize, "initialize", .{
        .protocolVersion = protocol_version,
        .clientCapabilities = empty_object,
        .clientInfo = .{ .name = "autocode", .version = "0.0.1" },
    });
    var phase: Phase = .initialize;
    var session: ?[]const u8 = null;
    defer if (session) |id| link.gpa.free(id);

    while (true) {
        const parsed = try link.next();
        defer parsed.deinit();
        const frame = parsed.value;
        if (!eq(get(frame, "jsonrpc"), "2.0")) return error.Protocol;

        // Inbound requests use a separate ID space from our outbound requests.
        const id = frame.object.get("id");
        if (frame.object.get("method")) |method| {
            if (method != .string) return error.Protocol;
            const params = get(frame, "params");
            if (id) |reverse_id| {
                switch (reverse_id) {
                    .integer, .float, .number_string, .string, .null => {},
                    else => return error.Protocol,
                }
                if (eq(method, "session/request_permission")) {
                    try permission(link, reverse_id, params, session);
                } else {
                    try link.send(.{
                        .jsonrpc = "2.0",
                        .id = reverse_id,
                        .@"error" = .{ .code = @as(i32, -32601), .message = "Method not found" },
                    });
                }
            } else if (eq(method, "session/update") and sessionMatches(params, session)) {
                try update(link, get(params, "update"));
            }
            continue;
        }

        const reply_id = wire.uint(id orelse continue) orelse continue;
        if (reply_id != @backingInt(phase)) continue;
        if (frame.object.contains("error")) return error.Protocol;
        const result = get(frame, "result");
        if (result != .object) return error.Protocol;
        switch (phase) {
            .initialize => {
                if (wire.uint(get(result, "protocolVersion")) != protocol_version) return error.Protocol;
                // The DSH harness uses an empty object for mcpServers, not an array.
                try request(link, .new_session, "session/new", .{ .cwd = cwd, .mcpServers = empty_object });
                phase = .new_session;
            },
            .new_session => {
                const id_string = wire.nativeId(result, "sessionId") orelse return error.Protocol;
                try link.emit(.{ .native_id = id_string });
                session = try link.gpa.dupe(u8, id_string);
                try request(link, .prompt, "session/prompt", .{
                    .sessionId = id_string,
                    .prompt = [_]struct { type: []const u8, text: []const u8 }{.{ .type = "text", .text = prompt }},
                });
                phase = .prompt;
            },
            .prompt => {
                if (result.object.contains("sessionId") and !sessionMatches(result, session)) return error.Protocol;
                const stop = get(result, "stopReason");
                if (eq(stop, "cancelled")) return .canceled;
                if (eq(stop, "end_turn") or eq(stop, "max_tokens") or
                    eq(stop, "max_turn_requests") or eq(stop, "refusal")) return .completed;
                return error.Protocol;
            },
        }
    }
}

fn request(link: wire.Link, phase: Phase, method: []const u8, params: anytype) !void {
    try link.send(.{ .jsonrpc = "2.0", .id = @backingInt(phase), .method = method, .params = params });
}

fn sessionMatches(params: wire.Value, session: ?[]const u8) bool {
    return eq(get(params, "sessionId"), session orelse return false);
}

fn update(link: wire.Link, value: wire.Value) !void {
    const kind = get(value, "sessionUpdate");
    if (eq(kind, "agent_message_chunk")) {
        const content = get(value, "content");
        if (eq(get(content, "type"), "text")) {
            try link.emit(.{ .text_delta = text(content, "text") orelse return error.Protocol });
        }
    } else if (eq(kind, "agent_thought_chunk")) {
        const content = get(value, "content");
        if (eq(get(content, "type"), "text")) {
            if (text(content, "text")) |delta| if (delta.len != 0) try link.emit(.{ .thought_delta = delta });
        }
    } else if (eq(kind, "tool_call") or eq(kind, "tool_call_update")) {
        const id = text(value, "toolCallId") orelse return error.Protocol;
        var detail: [4096]u8 = undefined;
        if (eq(kind, "tool_call")) try link.toolEvent(id, toolTitle(value), false, wire.jsonPreview(&detail, get(value, "rawInput")));
        const status = get(value, "status");
        if (eq(status, "completed") or eq(status, "failed")) {
            try link.toolEvent(id, null, eq(status, "failed"), wire.jsonPreview(&detail, get(value, "rawOutput")));
        }
    }
}

fn toolTitle(call: wire.Value) []const u8 {
    return text(call, "title") orelse text(call, "name") orelse "DSH tool";
}

fn permission(link: wire.Link, id: wire.Value, params: wire.Value, session: ?[]const u8) !void {
    if (!sessionMatches(params, session)) return permissionReply(link, id, null);
    const options = get(params, "options");
    if (options != .array) return permissionReply(link, id, null);
    const allow = optionId(options.array.items, "allow_once");
    const reject = optionId(options.array.items, "reject_once");
    const allow_once = allow orelse return permissionReply(link, id, reject);
    const call = get(params, "toolCall");
    const call_id = text(call, "toolCallId") orelse return permissionReply(link, id, null);
    if (call_id.len == 0) return permissionReply(link, id, null);
    const summary = try wire.dialogSummary(link.gpa, toolTitle(call), text(get(call, "rawInput"), "command") orelse "");
    defer link.gpa.free(summary);
    const approved = link.permission(summary) catch |err| {
        permissionReply(link, id, null) catch {}; // The worker may have closed the pipe on stop.
        return err;
    };
    try permissionReply(link, id, if (approved) allow_once else reject);
}

fn optionId(options: []const wire.Value, kind: []const u8) ?[]const u8 {
    for (options) |option| {
        if (!eq(get(option, "kind"), kind)) continue;
        const id = text(option, "optionId") orelse continue;
        if (id.len == 0) continue;
        // Do not select an ambiguous ID (including one shared with an always option).
        var count: usize = 0;
        for (options) |other| {
            if (eq(get(other, "optionId"), id)) count += 1;
        }
        return if (count == 1) id else null;
    }
    return null;
}

fn permissionReply(link: wire.Link, id: wire.Value, option: ?[]const u8) !void {
    if (option) |selected| {
        try link.send(.{
            .jsonrpc = "2.0",
            .id = id,
            .result = .{ .outcome = .{ .outcome = "selected", .optionId = selected } },
        });
    } else {
        try link.send(.{
            .jsonrpc = "2.0",
            .id = id,
            .result = .{ .outcome = .{ .outcome = "cancelled" } },
        });
    }
}
