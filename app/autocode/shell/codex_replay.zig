//! Imports completed text items from a single Codex exec JSONL turn. Never runs commands.
const std = @import("std");
const agent = @import("agent_session.zig");

pub const max_bytes = 4 * 1024 * 1024;
const max_line = 256 * 1024;
pub const Error = agent.Session.Error || error{ InvalidReplay, IncompleteReplay };

const Frame = struct {
    type: []const u8,
    item: ?Item = null,

    const Item = struct {
        type: []const u8,
        text: ?[]const u8 = null,
    };
};

/// Returns an owned transcript only after validating the full input. Tool items and
/// unknown event types are ignored, including their arguments and results.
pub fn load(gpa: std.mem.Allocator, bytes: []const u8) Error!agent.Session {
    if (bytes.len > max_bytes) return error.LimitExceeded;
    var result = agent.Session.init(gpa);
    errdefer result.deinit();
    var turn: ?u64 = null;
    var terminal = false;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        const frame = std.mem.trimEnd(u8, line, "\r");
        if (frame.len == 0) continue;
        if (frame.len > max_line) return error.LimitExceeded;
        const parsed = std.json.parseFromSlice(Frame, gpa, frame, .{
            .ignore_unknown_fields = true,
        }) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidReplay,
        };
        defer parsed.deinit();
        const message = parsed.value;
        if (std.mem.eql(u8, message.type, "turn.started")) {
            if (turn != null) return error.InvalidReplay;
            turn = try result.beginReplay();
        } else if (std.mem.eql(u8, message.type, "item.completed")) {
            if (terminal) return error.InvalidReplay;
            const generation = turn orelse return error.InvalidReplay;
            const item = message.item orelse return error.InvalidReplay;
            if (!std.mem.eql(u8, item.type, "agent_message")) continue;
            const text = item.text orelse return error.InvalidReplay;
            try result.apply(generation, .{ .text_completed = text });
        } else if (std.mem.eql(u8, message.type, "turn.completed") or
            std.mem.eql(u8, message.type, "turn.failed"))
        {
            if (terminal) return error.InvalidReplay;
            const generation = turn orelse return error.InvalidReplay;
            const ok = std.mem.eql(u8, message.type, "turn.completed");
            try result.apply(generation, .{ .done = if (ok) .completed else .failed });
            terminal = true;
        }
    }
    if (!terminal) return error.IncompleteReplay;
    return result;
}

test "Codex replay keeps separate replies and never displays tool arguments" {
    const recording =
        \\{"type":"thread.started","thread_id":"example"}
        \\{"type":"turn.started"}
        \\{"type":"item.completed","item":{"type":"command_execution","command":"private"}}
        \\{"type":"item.completed","item":{"type":"agent_message","text":"# First"}}
        \\{"type":"item.completed","item":{"type":"agent_message","text":"Second"}}
        \\{"type":"turn.failed"}
    ;
    var session = try load(std.testing.allocator, recording);
    defer session.deinit();
    const entries = session.transcript();
    try std.testing.expectEqual(@as(usize, 2), entries.len);
    try std.testing.expectEqualStrings("# First", entries[0].assistant.source());
    try std.testing.expectEqualStrings("Second", entries[1].assistant.source());
    try std.testing.expectEqual(agent.Outcome.failed, session.phase.finished);
}

test "Codex replay rejects truncated and wrongly ordered turns" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.IncompleteReplay, load(gpa, "{\"type\":\"turn.started\"}\r\n"));
    try std.testing.expectError(error.InvalidReplay, load(gpa, "{\"type\":\"turn.completed\"}"));
}
