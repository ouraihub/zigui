const std = @import("std");
const df = @import("zigui_dataflow");
const t = std.testing;
const io = t.io;
const limit: std.Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } };
const Fan = df.ReliableBroadcastBlock(u32);
const Buffer = df.BufferBlock(u32);
const Action = df.ActionBlock(u32);

test "a bound subscriber detaches on target failure without stalling the other sink" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const fan = try Fan.init(&g, .{ .capacity = 1 });
    const disk = try Buffer.init(&g, .{ .capacity = 1 });
    const alarm = try Buffer.init(&g, .{});
    try t.expectError(error.Cycle, fan.subscribeTo(&fan.input));
    const failed = try fan.subscribeTo(&disk.input);
    const live = try fan.subscribeTo(&alarm.input);
    try fan.input.post(1);
    try fan.input.post(2);
    try t.expectError(error.Full, fan.input.post(3));
    disk.node.fault(error.DiskFull);
    try t.expectError(error.Faulted, failed.node.completion.waitTimeout(io, limit));
    try t.expectEqual(error.DiskFull, failed.node.completion.cause().?);
    try t.expectEqual(1, failed.node.metrics().dropped);
    try t.expectError(error.Closed, fan.subscribeTo(&disk.input));
    try fan.input.post(3);
    fan.input.complete();
    for (1..4) |id| try t.expectEqual(id, alarm.output.tryReceive().?);
    try live.node.completion.waitTimeout(io, limit);
    try alarm.node.completion.waitTimeout(io, limit);
    try fan.node.completion.waitTimeout(io, limit);
}

test "reliable subscription starts at commit, no subscribers means no transfer, cancellation unblocks sender" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const fan = try Fan.init(&g, .{ .capacity = 1 });
    try t.expectError(error.Full, fan.input.post(0));
    const slow = try fan.subscribe();
    try fan.input.post(1);
    const fast = try fan.subscribe();
    try t.expect(fast.output.tryReceive() == null);
    try t.expectError(error.Full, fan.input.post(2));
    var pending = try io.concurrent(df.Target(u32).sendTimeout, .{ &fan.input, io, 2, limit });
    defer pending.cancel(io) catch {};
    slow.unsubscribe();
    slow.unsubscribe();
    try pending.await(io);
    try t.expectEqual(1, slow.node.metrics().dropped);
    try t.expectError(error.Canceled, slow.node.completion.waitTimeout(io, limit));
    try t.expectEqual(2, fast.output.tryReceive().?);
    try t.expect(fast.output.tryReceive() == null);
    fan.node.complete();
    try fan.node.completion.waitTimeout(io, limit);
    try t.expectError(error.Closed, fan.subscribe());
}

test "a fault during drain invalidates reservations, reaches subscribers and preserves the original cause" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const fan = try Fan.init(&g, .{});
    const sub = try fan.subscribe();
    const b = try Buffer.init(&g, .{});
    _ = try b.output.linkTo(&fan.input, .{});
    try t.expectError(error.Cycle, sub.output.linkTo(&b.input, .{}));
    try b.input.post(42);
    const hold = sub.output.reserve().?;
    fan.input.complete();
    fan.node.fault(error.SensorFailed);
    try t.expectError(error.InvalidReservation, hold.consume());
    try t.expectError(error.Faulted, sub.node.completion.waitTimeout(io, limit));
    try t.expectError(error.Faulted, fan.node.completion.waitTimeout(io, limit));
    try t.expectEqual(error.SensorFailed, sub.node.completion.cause().?);
    try t.expectEqual(1, sub.node.metrics().dropped);
}

test "cancel a whole branch before propagation; still route queued upstream items to a replacement" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    var other = df.Graph.init(t.allocator, io);
    defer other.deinit();
    const outside = try Buffer.init(&other, .{});
    const src = try Buffer.init(&g, .{});
    const a = try Buffer.init(&g, .{ .capacity = 1 });
    const b = try Buffer.init(&g, .{ .capacity = 1 });
    _ = try src.output.linkTo(&a.input, .{});
    _ = try a.output.linkTo(&b.input, .{ .propagate_completion = true });
    try t.expectError(error.DifferentGraph, g.cancelStages(&.{ &a.node, &outside.node }));
    try t.expectError(error.DifferentGraph, a.input.sendWithToken(&outside.node.token, 12, limit));
    try t.expectError(error.DifferentGraph, b.output.receiveWithToken(&outside.node.token, limit));
    try t.expectError(error.DifferentGraph, df.Propagator(u32, u32).init(&a.input, &outside.output));
    for (1..4) |i| try src.input.post(@intCast(i));
    try g.cancelStages(&.{ &a.node, &b.node });
    for ([_]*Buffer{ a, b }) |branch| {
        try t.expectError(error.Canceled, branch.node.completion.waitTimeout(io, limit));
        try t.expectEqual(1, branch.node.metrics().dropped);
    }
    const fallback = try Buffer.init(&g, .{});
    _ = try src.output.linkTo(&fallback.input, .{});
    try t.expectEqual(3, fallback.output.tryReceive().?);
    try src.input.post(4);
    try t.expectEqual(4, fallback.output.tryReceive().?);
}

test "stage token interrupts both waiting directions and cannot commit a stale non-greedy offer" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const side = try Buffer.init(&g, .{});
    const join = try df.JoinBlock(u32, u32).init(&g, .{ .greedy = false });
    const stage = try Buffer.init(&g, .{});
    const token = &stage.node.token;
    var sender = try io.concurrent(df.Target(u32).sendWithToken, .{ &join.inputs[0], token, 17, limit });
    defer sender.cancel(io) catch {};
    var reader = try io.concurrent(df.Source(u32).receiveWithToken, .{ &side.output, token, limit });
    defer _ = reader.cancel(io) catch null;
    const start = std.Io.Timestamp.now(io, .awake);
    while (join.node.metrics().postponed == 0) {
        if (start.durationTo(.now(io, .awake)).nanoseconds > std.time.ns_per_s * 4) return error.Timeout;
        std.atomic.spinLoopHint();
    }
    stage.node.cancel();
    const partner = try Buffer.init(&g, .{});
    _ = try partner.output.linkTo(&join.inputs[1], .{});
    try partner.input.post(9);
    try side.input.post(42);
    try t.expectError(error.Canceled, sender.await(io));
    try t.expectError(error.Canceled, reader.await(io));
    try t.expectError(error.Canceled, side.output.receiveWithToken(token, limit));
    try t.expectEqual(42, side.output.tryReceive().?);
    try t.expectEqual(9, partner.output.tryReceive().?);
    try t.expectEqual(0, join.node.metrics().accepted);
    try t.expect(join.output.tryReceive() == null);
}

fn again(_: *anyopaque, _: *const df.Token, value: u32) !?u32 {
    return value + 1;
}

test "a runaway return edge faults at its budget rather than retrying indefinitely" {
    var ctx: u8 = 0;
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const q = try Buffer.init(&g, .{ .capacity = 1 });
    const Loop = df.Feedback(u32);
    try t.expectError(error.InvalidOptions, Loop.init(&q.input, .{ .max_iterations = 0 }, again, &ctx));
    const back = try Loop.init(&q.input, .{ .max_iterations = 5 }, again, &ctx);
    _ = try q.output.linkTo(&back.input, .{ .propagate_completion = true });
    try q.input.post(0);
    try t.expectError(error.Faulted, back.node.completion.waitTimeout(io, limit));
    try t.expectEqual(error.IterationLimit, back.node.completion.cause().?);
    try t.expectEqual(5, q.node.metrics().accepted);
    try t.expectError(error.Faulted, q.node.completion.waitTimeout(io, limit));
}

test "full return destination times out and can also be canceled without stopping the graph" {
    for ([_]bool{ false, true }) |cancel| {
        var ctx: u8 = 0;
        var g = df.Graph.init(t.allocator, io);
        defer g.deinit();
        const q = try Buffer.init(&g, .{ .capacity = 1 });
        try q.input.post(7);
        const back = try df.Feedback(u32).init(&q.input, .{
            .max_iterations = 3,
            .timeout = .{ .clock = .awake, .raw = .fromMilliseconds(if (cancel) 10000 else 2) },
        }, again, &ctx);
        try back.input.post(0);
        if (cancel) {
            back.node.cancel();
            try t.expectError(error.Canceled, back.node.completion.waitTimeout(io, limit));
            try t.expectEqual(7, q.output.tryReceive().?);
        } else {
            try t.expectError(error.Faulted, back.node.completion.waitTimeout(io, limit));
            try t.expectEqual(error.Timeout, back.node.completion.cause().?);
        }
    }
}

const Driver = struct {
    fail: bool = false,
    next: u32 = 0,
    closed: usize = 0,
    cause: ?anyerror = null,
    cleanup_graph: *df.Graph,
    fn produce(raw: *anyopaque, tok: *const df.Token, out: *df.Emitter(u32)) !void {
        const self: *Driver = @ptrCast(@alignCast(raw));
        if (self.fail) return error.Disconnected;
        for (0..80) |id| {
            try tok.check();
            try out.emit(@intCast(id));
        }
    }
    fn write(raw: *anyopaque, _: *const df.Token, value: u32) !void {
        const self: *Driver = @ptrCast(@alignCast(raw));
        if (value != self.next) return error.MissedFrame;
        self.next += 1;
    }
    fn fault(raw: *anyopaque, err: anyerror) void {
        const self: *Driver = @ptrCast(@alignCast(raw));
        self.cause = err;
    }
    fn close(raw: *anyopaque) void {
        const self: *Driver = @ptrCast(@alignCast(raw));
        // Re-entry proves that hooks execute outside the routing lock.
        self.cleanup_graph.lock();
        defer self.cleanup_graph.unlock();
        self.closed += 1;
    }
    const hooks: df.Hooks = .{ .close = close, .fault = fault };
};

test "third party producer and consumer preserve FIFO through an encapsulated stage or propagate failure" {
    for ([_]bool{ false, true }) |fail| {
        var g = df.Graph.init(t.allocator, io);
        var driver: Driver = .{ .fail = fail, .cleanup_graph = &g };
        var writer: Driver = .{ .cleanup_graph = &g };
        defer g.deinit();
        const source = try df.CustomSource(u32).initWithHooks(&g, .{ .capacity = 1 }, Driver.produce, &driver, Driver.hooks);
        const sink = try Action.initWithHooks(&g, .{ .capacity = 2 }, Driver.write, &writer, Driver.hooks);
        const left = try Buffer.init(&g, .{});
        const right = try Buffer.init(&g, .{});
        _ = try left.output.linkTo(&right.input, .{ .propagate_completion = true });
        const component = try df.Propagator(u32, u32).init(&left.input, &right.output);
        _ = try component.output.linkTo(&sink.input, .{ .propagate_completion = true });
        _ = try source.output.linkTo(component.input, .{ .propagate_completion = true });
        if (fail) {
            try t.expectError(error.Faulted, sink.node.completion.waitTimeout(io, limit));
            try t.expectEqual(error.Disconnected, component.completion.cause().?);
            try t.expectEqual(error.Disconnected, writer.cause.?);
            try t.expectEqual(error.Disconnected, driver.cause.?);
        } else {
            try sink.node.completion.waitTimeout(io, limit);
            try t.expectEqual(80, writer.next);
            try t.expect(driver.cause == null and writer.cause == null);
        }
        try t.expectEqual(1, driver.closed);
        try t.expectEqual(1, writer.closed);
    }
}

test "cancel a blocked source and reject new extensions on stopped graph without invoking callbacks" {
    var g = df.Graph.init(t.allocator, io);
    var state: Driver = .{ .cleanup_graph = &g };
    defer g.deinit();
    const S = df.CustomSource(u32);
    const src = try S.initWithHooks(&g, .{ .capacity = 1 }, Driver.produce, &state, Driver.hooks);
    const start = std.Io.Timestamp.now(io, .awake);
    while (src.output.tryReceive() == null) {
        if (start.durationTo(.now(io, .awake)).nanoseconds > std.time.ns_per_s * 4) return error.Timeout;
        std.atomic.spinLoopHint();
    }
    src.node.cancel();
    try t.expectError(error.Canceled, src.node.completion.waitTimeout(io, limit));
    try t.expectEqual(1, state.closed);
    try t.expect(state.cause == null);
    g.cancel();
    try t.expectError(error.Closed, S.initWithHooks(&g, .{}, Driver.produce, &state, Driver.hooks));
    try t.expectEqual(1, state.closed);
}
