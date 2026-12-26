//! Turn holds its mutex across admission and publication. The host always
//! takes the entire batch, so the next batch starts at offset zero.
const std = @import("std");
const Event = @import("autocode_agent_events").Event;
const Allocator = std.mem.Allocator;

pub const EventPipe = struct {
    items: [capacity]Event = undefined,
    count: usize = 0,
    bytes: usize = 0,
    frames: usize = 0,

    pub const capacity = 128;
    const max_bytes = 4 * 1024 * 1024;
    const max_events = 65_536;

    pub fn deinit(self: *EventPipe, gpa: Allocator) void {
        for (self.items[0..self.count]) |event| release(gpa, event);
    }

    pub fn take(self: *EventPipe, out: *[capacity]Event) usize {
        const len = self.count;
        @memcpy(out[0..len], self.items[0..len]);
        self.count = 0;
        return len;
    }

    pub fn send(self: *EventPipe, gpa: Allocator, event: Event) (Allocator.Error || error{LimitExceeded})!void {
        std.debug.assert(self.count < capacity);
        const size = switch (event) {
            .text_delta, .text_completed, .thought_delta, .native_id => |text| text.len,
            .tool_started => |item| item.label.len + item.input.len,
            .tool_finished => |item| item.output.len,
            .permission_requested => |item| item.summary.len,
            else => 0,
        };
        if (size > max_bytes - self.bytes or self.frames == max_events) return error.LimitExceeded;
        self.items[self.count] = switch (event) {
            .text_delta => |text| .{ .text_delta = try gpa.dupe(u8, text) },
            .text_completed => |text| .{ .text_completed = try gpa.dupe(u8, text) },
            .thought_delta => |text| .{ .thought_delta = try gpa.dupe(u8, text) },
            .native_id => |text| .{ .native_id = try gpa.dupe(u8, text) },
            .tool_started => |item| blk: {
                const label = try gpa.dupe(u8, item.label);
                errdefer gpa.free(label);
                break :blk .{ .tool_started = .{ .id = item.id, .label = label, .input = try gpa.dupe(u8, item.input) } };
            },
            .tool_finished => |item| .{ .tool_finished = .{ .id = item.id, .failed = item.failed, .output = try gpa.dupe(u8, item.output) } },
            .permission_requested => |item| .{ .permission_requested = .{ .id = item.id, .summary = try gpa.dupe(u8, item.summary) } },
            else => event,
        };
        self.count += 1;
        self.bytes += size;
        self.frames += 1;
    }

    pub fn release(gpa: Allocator, event: Event) void {
        switch (event) {
            .text_delta, .text_completed, .thought_delta, .native_id => |text| gpa.free(text),
            .tool_started => |item| {
                gpa.free(item.label);
                gpa.free(item.input);
            },
            .tool_finished => |item| gpa.free(item.output),
            .permission_requested => |item| gpa.free(item.summary),
            else => {},
        }
    }
};

const t = std.testing;

test "turn owns borrowed payloads, transfers a full FIFO and frees unread events" {
    var pipe: EventPipe = .{};
    defer pipe.deinit(t.allocator);
    var temp = "original".*;
    try pipe.send(t.allocator, .{ .text_delta = &temp });
    @memset(&temp, 'x');
    try pipe.send(t.allocator, .{ .permission_requested = .{ .id = 4, .summary = "question" } });
    for (2..EventPipe.capacity) |i| try pipe.send(t.allocator, .{ .tool_started = .{ .id = i, .label = "Read", .input = "file" } });
    var batch: [EventPipe.capacity]Event = undefined;
    const len = pipe.take(&batch);
    defer for (batch[0..len]) |event| EventPipe.release(t.allocator, event);
    try t.expectEqual(EventPipe.capacity, len);
    try t.expectEqualStrings("original", batch[0].text_delta);
    try t.expectEqual(4, batch[1].permission_requested.id);
    for (batch[2..len], 2..) |event, i| try t.expectEqual(i, event.tool_started.id);
    try pipe.send(t.allocator, .{ .text_delta = "unread" });
}

test "turn byte and event budgets do not reset when the host drains" {
    var pipe: EventPipe = .{};
    defer pipe.deinit(t.allocator);
    pipe.bytes = EventPipe.max_bytes - 1;
    try pipe.send(t.allocator, .{ .text_completed = "a" });
    var batch: [EventPipe.capacity]Event = undefined;
    try t.expectEqual(1, pipe.take(&batch));
    EventPipe.release(t.allocator, batch[0]);
    try t.expectError(error.LimitExceeded, pipe.send(t.allocator, .{ .native_id = "id" }));
    pipe.frames = EventPipe.max_events - 1;
    try pipe.send(t.allocator, .text_boundary);
    try t.expectError(error.LimitExceeded, pipe.send(t.allocator, .text_boundary));
}
