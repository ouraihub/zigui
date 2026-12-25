//! Pi Native JSONL (`--mode rpc`). A prompt acknowledgement is not a turn boundary.
const wire = @import("wire.zig");
const get = wire.get;
const eq = wire.eq;
const text = wire.text;

pub fn run(link: wire.Link, prompt: []const u8, selection: ?@import("autocode_agent_events").ModelChoice) !wire.Outcome {
    try link.send(.{ .type = "get_state", .id = "state" });
    var sent = false;
    var outcome: wire.Outcome = .completed;
    while (true) {
        const parsed = try link.next();
        defer parsed.deinit();
        const frame = parsed.value;
        const kind = get(frame, "type");
        if (eq(kind, "response")) {
            const id = get(frame, "id");
            if (!sent and eq(id, "state")) {
                if (!eq(get(frame, "command"), "get_state") or !wire.yes(get(frame, "success"))) return error.Protocol;
                const data = get(frame, "data");
                if (selection) |choice| {
                    const actual = get(data, "model");
                    if (!eq(get(actual, "id"), choice.id) or !eq(get(actual, "provider"), choice.provider.?)) return error.SelectionFailed;
                }
                if (wire.nativeId(data, "sessionId")) |native_id| try link.emit(.{ .native_id = native_id });
                try link.send(.{ .type = "prompt", .id = "prompt", .message = prompt });
                sent = true;
            } else if (sent and eq(id, "prompt")) {
                if (!eq(get(frame, "command"), "prompt")) return error.Protocol;
                if (!wire.yes(get(frame, "success"))) return error.PromptRejected;
                if (eq(get(get(frame, "data"), "disposition"), "handled")) return .completed;
            }
            continue;
        }
        if (!sent) continue;
        if (eq(kind, "agent_settled")) return if (wire.yes(get(frame, "aborted"))) .canceled else outcome;
        if (eq(kind, "message_update")) {
            try link.assistantDelta(get(frame, "assistantMessageEvent"));
        } else if (eq(kind, "message_end")) {
            const msg = get(frame, "message");
            if (!eq(get(msg, "role"), "assistant")) continue;
            const reason = get(msg, "stopReason");
            outcome = if (eq(reason, "error")) .failed else if (eq(reason, "aborted")) .canceled else .completed;
            try link.emit(.text_boundary);
        } else if (eq(kind, "tool_execution_start")) {
            try link.tool(frame, true);
        } else if (eq(kind, "tool_execution_end")) {
            try link.tool(frame, false);
        } else if (eq(kind, "extension_ui_request")) {
            try dialog(link, frame);
        }
    }
}

fn dialog(link: wire.Link, frame: wire.Value) !void {
    const method = get(frame, "method");
    if (eq(method, "confirm")) {
        const id = text(frame, "id") orelse return error.Protocol;
        const title = text(frame, "title") orelse "Pi";
        const message = text(frame, "message") orelse "";
        const summary = try wire.dialogSummary(link.gpa, title, message);
        defer link.gpa.free(summary);
        const timeout = if (wire.uint(get(frame, "timeout"))) |ms| @import("std").math.cast(u32, ms) else null;
        const confirmed = try link.permissionTimeout(summary, timeout);
        try link.send(.{ .type = "extension_ui_response", .id = id, .confirmed = confirmed });
    } else if (eq(method, "select") or eq(method, "input") or eq(method, "editor")) {
        const id = text(frame, "id") orelse return error.Protocol;
        try link.send(.{ .type = "extension_ui_response", .id = id, .cancelled = true });
    }
}
