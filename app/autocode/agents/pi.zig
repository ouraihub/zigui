//! Pi Native JSONL (`--mode rpc`). A prompt acknowledgement is not a turn boundary.
const wire = @import("wire.zig");
const get = wire.get;
const eq = wire.eq;
const text = wire.text;

pub fn run(link: wire.Link, _: []const u8, prompt: []const u8) !wire.Outcome {
    try link.send(.{ .type = "get_state", .id = @as(u64, 1) });
    var sent = false;
    var outcome: wire.Outcome = .completed;
    while (true) {
        const parsed = try link.next();
        defer parsed.deinit();
        const frame = parsed.value;
        const kind = get(frame, "type");
        if (eq(kind, "response")) {
            const id = wire.uint(get(frame, "id")) orelse continue;
            if (!sent and id == 1) {
                if (!eq(get(frame, "command"), "get_state") or !wire.yes(get(frame, "success"))) return error.Protocol;
                try link.send(.{ .type = "prompt", .id = @as(u64, 2), .message = prompt });
                sent = true;
            } else if (sent and id == 2) {
                if (!eq(get(frame, "command"), "prompt") or !wire.yes(get(frame, "success"))) return error.Protocol;
                if (eq(get(get(frame, "data"), "disposition"), "handled")) return .completed;
            }
            continue;
        }
        if (!sent) continue;
        if (eq(kind, "agent_settled")) return if (wire.yes(get(frame, "aborted"))) .canceled else outcome;
        if (eq(kind, "message_update")) {
            const delta = get(frame, "assistantMessageEvent");
            if (eq(get(delta, "type"), "text_delta")) {
                try link.emit(.{ .text_delta = text(delta, "delta") orelse return error.Protocol });
            }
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
