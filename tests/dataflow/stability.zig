const std = @import("std");
const df = @import("zigui_dataflow");
const t = std.testing;
const io = t.io;
const limit: std.Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(15) } };
const Buffer = df.BufferBlock(usize);
const Action = df.ActionBlock(usize);

test "four producers deliver 12288 messages exactly once through bounded queues" {
    const per = 3072;
    const State = struct {
        input: *df.Target(usize),
        deadline: std.Io.Timeout,
        next: [4]usize = @splat(0),
        in_order: bool = true,

        fn produce(self: *@This(), producer: usize) !void {
            for (0..per) |i| try self.input.sendTimeout(io, producer * per + i, self.deadline);
        }

        fn collect(ctx: *anyopaque, _: *const df.Token, id: usize) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            // The serial sink must see every producer's complete sequence, in any interleaving.
            const producer = id / per;
            if (producer >= self.next.len or id % per != self.next[producer]) {
                self.in_order = false;
                return;
            }
            self.next[producer] += 1;
        }
    };
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const queue = try Buffer.init(&g, .{ .capacity = 7 });
    var state: State = .{ .input = &queue.input, .deadline = limit.toDeadline(io) };
    const sink = try Action.init(&g, .{ .capacity = 5 }, State.collect, &state);
    _ = try queue.output.linkTo(&sink.input, .{ .propagate_completion = true });

    var a = try io.concurrent(State.produce, .{ &state, 0 });
    defer a.cancel(io) catch {};
    var b = try io.concurrent(State.produce, .{ &state, 1 });
    defer b.cancel(io) catch {};
    var c = try io.concurrent(State.produce, .{ &state, 2 });
    defer c.cancel(io) catch {};
    try state.produce(3);
    try a.await(io);
    try b.await(io);
    try c.await(io);
    queue.input.complete();
    try sink.node.completion.waitTimeout(io, state.deadline);
    try t.expect(state.in_order);
    for (state.next) |count| try t.expectEqual(per, count);
    const sent = queue.node.metrics();
    const received = sink.node.metrics();
    try t.expectEqual(per * state.next.len, sent.accepted);
    try t.expectEqual(sent.accepted, sent.delivered);
    try t.expectEqual(sent.delivered, received.accepted);
    try t.expectEqual(0, sent.dropped + received.dropped);
    try t.expectEqual(0, sent.queued + received.queued + received.running);
}

test "graph cancellation wakes both postponed producers without transferring their messages" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const join = try df.JoinBlock(usize, usize).init(&g, .{ .capacity = 1, .greedy = false });
    const start = std.Io.Timestamp.now(io, .awake);
    const deadline = limit.toDeadline(io);
    const send = df.Target(usize).sendTimeout;
    var a = try io.concurrent(send, .{ &join.inputs[0], io, 1, deadline });
    defer a.cancel(io) catch {};
    var b = try io.concurrent(send, .{ &join.inputs[0], io, 2, deadline });
    defer b.cancel(io) catch {};
    // No partner can commit either offer. Observe both waits, not just task startup.
    while (join.node.metrics().postponed < 2) {
        if (start.durationTo(.now(io, .awake)).nanoseconds > 5 * std.time.ns_per_s)
            return error.Timeout;
        std.atomic.spinLoopHint();
    }
    g.cancel();
    try t.expectError(error.Closed, a.await(io));
    try t.expectError(error.Closed, b.await(io));
    try t.expectError(error.Canceled, join.node.completion.waitTimeout(io, deadline));
    try t.expectError(error.Closed, join.inputs[1].post(3));
    try t.expectEqual(0, join.node.metrics().accepted);
    try t.expect(join.output.tryReceive() == null);
}

test "callback feedback drains 10240 steps across 40 graph lifetimes without cyclic links" {
    const steps = 256;
    const State = struct {
        input: *df.Target(usize),
        next: usize = 0,

        fn advance(ctx: *anyopaque, token: *const df.Token, value: usize) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try token.check();
            if (value != self.next) return error.UnexpectedStep;
            self.next += 1;
            if (self.next == steps) return self.input.complete();
            // The running callback holds the sink's only credit; buffer the next turn.
            try self.input.post(self.next);
            if (value == 0) try t.expectError(error.Full, self.input.post(steps));
        }
    };
    const deadline = limit.toDeadline(io);
    for (0..40) |_| {
        var g = df.Graph.init(t.allocator, io);
        defer g.deinit();
        const queue = try Buffer.init(&g, .{ .capacity = 1 });
        var state: State = .{ .input = &queue.input };
        const sink = try Action.init(&g, .{ .capacity = 1 }, State.advance, &state);
        _ = try queue.output.linkTo(&sink.input, .{ .propagate_completion = true });
        try queue.input.post(0);
        try sink.node.completion.waitTimeout(io, deadline);
        try t.expectEqual(df.Status.completed, queue.node.completion.status());
        try t.expectEqual(steps, state.next);
        try t.expectEqual(steps, queue.node.metrics().delivered);
        try t.expectEqual(steps, sink.node.metrics().accepted);
        try t.expectError(error.Closed, queue.input.post(0));
    }
}
