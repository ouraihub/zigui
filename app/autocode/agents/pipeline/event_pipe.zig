//! One adapter producer, one host consumer. The graph copies values, not the
//! byte slices borrowed from the JSONL reader; this boundary owns those bytes.
const std = @import("std");
const df = @import("zigui_dataflow");
const Event = @import("autocode_agent_events").Event;
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const EventPipe = struct {
    graph: df.Graph,
    buffer: *df.BufferBlock(Event),
    bytes: usize = 0,
    frames: usize = 0,

    pub const capacity = 128;
    const max_bytes = 4 * 1024 * 1024;
    const max_events = 65_536;

    /// Initialize only at the final address in Turn.
    pub fn init(self: *EventPipe, gpa: Allocator, io: Io) df.InitError!void {
        self.graph = .init(gpa, io);
        errdefer self.graph.deinit();
        self.buffer = try df.BufferBlock(Event).init(&self.graph, .{ .capacity = capacity });
        self.bytes = 0;
        self.frames = 0;
    }

    pub fn close(self: *EventPipe) void {
        // Graceful close unblocks send without throwing away owned payloads.
        self.buffer.input.complete();
    }

    pub fn deinit(self: *EventPipe) void {
        self.close();
        while (self.buffer.output.tryReceive()) |event| release(self.graph.allocator, event);
        self.graph.deinit();
    }

    pub fn take(self: *EventPipe, out: *[capacity]Event) usize {
        return self.buffer.output.tryReceiveAll(out).len;
    }

    pub fn send(self: *EventPipe, event: Event, deadline: Io.Timeout) (Allocator.Error || df.SendError || error{ LimitExceeded, Timeout })!void {
        const size = switch (event) {
            .text_delta, .text_completed, .thought_delta, .native_id => |text| text.len,
            .tool_started => |item| item.label.len + item.input.len,
            .tool_finished => |item| item.output.len,
            .permission_requested => |item| item.summary.len,
            else => 0,
        };
        if (size > max_bytes - self.bytes or self.frames == max_events) return error.LimitExceeded;
        const gpa = self.graph.allocator;
        const owned: Event = switch (event) {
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
        errdefer release(gpa, owned);
        try self.buffer.input.sendTimeout(self.graph.io, owned, deadline);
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
const limit: Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(3) } };

test "turn retains copied events through close and releases every undelivered slice" {
    var pipe: EventPipe = undefined;
    try pipe.init(t.allocator, t.io);
    defer pipe.deinit();
    var temp = "original".*;
    try pipe.send(.{ .text_delta = &temp }, limit);
    @memset(&temp, 'x');
    try pipe.send(.{ .permission_requested = .{ .id = 4, .summary = "question" } }, limit);
    for (2..EventPipe.capacity) |i| try pipe.send(.{ .tool_started = .{ .id = i, .label = "Read", .input = "file" } }, limit);
    try t.expectError(error.Timeout, pipe.send(.{ .text_delta = "not retained" }, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(1) } }));
    var pending = try t.io.concurrent(EventPipe.send, .{ &pipe, Event{ .text_delta = "late" }, limit });
    pipe.close();
    try t.expectError(error.Closed, pending.await(t.io));
    var batch: [EventPipe.capacity]Event = undefined;
    const len = pipe.take(&batch);
    defer for (batch[0..len]) |event| EventPipe.release(t.allocator, event);
    try t.expectEqual(EventPipe.capacity, len);
    try t.expectEqualStrings("original", batch[0].text_delta);
    try t.expectEqual(4, batch[1].permission_requested.id);
    for (batch[2..len], 2..) |event, i| try t.expectEqual(i, event.tool_started.id);
    try pipe.buffer.node.completion.waitTimeout(t.io, limit);
}

test "turn byte and event budgets do not reset when the host drains" {
    var pipe: EventPipe = undefined;
    try pipe.init(t.allocator, t.io);
    defer pipe.deinit();
    pipe.bytes = EventPipe.max_bytes - 1;
    try pipe.send(.{ .text_completed = "a" }, limit);
    var batch: [EventPipe.capacity]Event = undefined;
    try t.expectEqual(1, pipe.take(&batch));
    EventPipe.release(t.allocator, batch[0]);
    try t.expectError(error.LimitExceeded, pipe.send(.{ .native_id = "id" }, limit));
    pipe.frames = EventPipe.max_events - 1;
    try pipe.send(.text_boundary, limit);
    try t.expectError(error.LimitExceeded, pipe.send(.text_boundary, limit));
}
