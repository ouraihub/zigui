const std = @import("std");
const df = @import("zigui_dataflow");
const t = std.testing;
const io = t.io;
const limit: std.Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } };
const Buffer = df.BufferBlock(u32);

test "four concurrent producers and two consumers transfer each unique sample once" {
    const per = 128;
    const State = struct {
        queue: *Buffer,
        counts: [per * 4]std.atomic.Value(u32) = @splat(.init(0)),
        fn produce(self: *@This(), base: u32) !void {
            for (0..per) |i| {
                try self.queue.input.sendTimeout(io, base + @as(u32, @intCast(i)), limit);
            }
        }
        fn collect(self: *@This()) !void {
            while (true) {
                const id = self.queue.output.receive(io) catch |e| switch (e) {
                    error.Closed => return,
                    error.Canceled => return e,
                };
                _ = self.counts[id].fetchAdd(1, .monotonic);
            }
        }
    };
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    var state: State = .{ .queue = try Buffer.init(&g, .{ .capacity = 3 }) };
    var first = try io.concurrent(State.collect, .{&state});
    defer first.cancel(io) catch {};
    var second = try io.concurrent(State.collect, .{&state});
    defer second.cancel(io) catch {};
    var a = try io.concurrent(State.produce, .{ &state, 0 });
    defer a.cancel(io) catch {};
    var b = try io.concurrent(State.produce, .{ &state, per });
    defer b.cancel(io) catch {};
    var c = try io.concurrent(State.produce, .{ &state, 2 * per });
    defer c.cancel(io) catch {};
    try state.produce(3 * per);
    try a.await(io);
    try b.await(io);
    try c.await(io);
    state.queue.node.complete();
    try first.await(io);
    try second.await(io);
    for (&state.counts) |*count| try t.expectEqual(1, count.load(.acquire));
}

test "worker retains its async future until result, and output holds the input credit" {
    const Block = df.TransformBlock(u32, u32);
    const State = struct {
        ready: std.Io.Event = .unset,
        fn calculate(ctx: *anyopaque, token: *const df.Token, v: u32) anyerror!u32 {
            try token.check();
            const s: *@This() = @ptrCast(@alignCast(ctx));
            s.ready.set(io);
            return v * 2;
        }
        fn start(
            ctx: *anyopaque,
            token: *const df.Token,
            v: u32,
        ) std.Io.ConcurrentError!Block.Future {
            return io.concurrent(calculate, .{ ctx, token, v });
        }
    };
    var state: State = .{};
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try Block.initAsync(&g, .{ .capacity = 1 }, State.start, &state);
    try b.input.post(21);
    try state.ready.waitTimeout(io, limit);
    try t.expectError(error.Full, b.input.post(10));
    try t.expectEqual(42, try b.output.receive(io));
    try b.input.post(10);
    b.node.complete();
    try t.expectEqual(20, try b.output.receive(io));
    try b.node.completion.waitTimeout(io, limit);
}

test "graph deinit requests cancellation and joins a running delegate without manual join" {
    const State = struct {
        started: std.Io.Event = .unset,
        canceled: bool = false,
        fn run(ctx: *anyopaque, token: *const df.Token, _: u8) anyerror!void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            s.started.set(io);
            const start = std.Io.Timestamp.now(io, .awake);
            while (true) {
                token.check() catch {
                    s.canceled = true;
                    return;
                };
                if (start.durationTo(.now(io, .awake)).nanoseconds > 5 * std.time.ns_per_s)
                    return error.Timeout;
                std.atomic.spinLoopHint();
            }
        }
    };
    var state: State = .{};
    {
        var g = df.Graph.init(t.allocator, io);
        defer g.deinit();
        const a = try df.ActionBlock(u8).init(&g, .{}, State.run, &state);
        try a.input.post(1);
        try state.started.waitTimeout(io, limit);
    }
    try t.expect(state.canceled);
}

test "non-greedy matching must not consume the same source twice or strand a valid pair" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const j = try df.JoinBlock(u32, u32).init(&g, .{ .greedy = false });
    const shared = try Buffer.init(&g, .{});
    const extra = try Buffer.init(&g, .{});
    _ = try shared.output.linkTo(&j.inputs[0], .{});
    _ = try shared.output.linkTo(&j.inputs[1], .{});
    _ = try extra.output.linkTo(&j.inputs[0], .{});
    try shared.input.post(2);
    try t.expect(j.output.tryReceive() == null);
    try extra.input.post(3);
    const pair = j.output.tryReceive().?;
    try t.expect(pair[0] == 3 and pair[1] == 2);
    try t.expect(shared.output.tryReceive() == null);
    try t.expect(extra.output.tryReceive() == null);
}

test "cross-graph links are rejected and prepending a link changes routing priority" {
    var a = df.Graph.init(t.allocator, io);
    defer a.deinit();
    var b = df.Graph.init(t.allocator, io);
    defer b.deinit();
    const src = try Buffer.init(&a, .{});
    const foreign = try Buffer.init(&b, .{});
    try t.expectError(error.DifferentGraph, src.output.linkTo(&foreign.input, .{}));
    const one = try Buffer.init(&a, .{});
    const two = try Buffer.init(&a, .{});
    _ = try src.output.linkTo(&one.input, .{});
    _ = try src.output.linkTo(&two.input, .{ .append = false, .max_messages = 1 });
    try src.input.post(5);
    try src.input.post(6);
    try t.expectEqual(5, two.output.tryReceive().?);
    try t.expectEqual(6, one.output.tryReceive().?);
}
