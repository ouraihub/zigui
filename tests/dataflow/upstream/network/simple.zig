const std = @import("std");
const t = std.testing;
const df = @import("zigui_dataflow");
const io = t.io;
const limit: std.Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } };
const n = 1000;
const Buffer = df.BufferBlock(usize);
const Action = df.ActionBlock(usize);
const Transform = df.TransformBlock(usize, usize);
const Batch = df.BatchBlock(usize, 1);
const Mixed = df.BatchedJoinBlock(usize, usize, 1);
const Pair = df.JoinBlock(usize, u32);

fn identity(_: *anyopaque, _: *const df.Token, x: usize) !usize {
    return x;
}
fn twice(_: *anyopaque, _: *const df.Token, x: usize) !usize {
    return x * 2;
}
fn all(_: usize) bool {
    return true;
}
fn even(x: usize) bool {
    return x % 2 == 0;
}
fn repeat(_: *anyopaque, _: *const df.Token, _: usize, out: *df.Emitter(usize)) !void {
    try out.emit(1);
}

const Sequence = struct {
    count: usize = 0,
    stride: usize = 1,
    initial: usize = 0,
    fn accept(ctx: *anyopaque, _: *const df.Token, value: usize) !void {
        const self: *Sequence = @ptrCast(@alignCast(ctx));
        if (value != self.initial + self.count * self.stride) return error.OutOfOrder;
        self.count += 1;
    }
    fn batch(ctx: *anyopaque, token: *const df.Token, value: Batch.Output) !void {
        if (value.len != 1) return error.BadBatch;
        try accept(ctx, token, value.items[0]);
    }
    fn mixed(ctx: *anyopaque, token: *const df.Token, value: Mixed.Output) !void {
        const self: *Sequence = @ptrCast(@alignCast(ctx));
        if (value[0].len + value[1].len != 1) return error.BadBatch;
        const part = if (self.count % 2 == 0) value[0] else value[1];
        if (part.len != 1) return error.WrongPort;
        try accept(ctx, token, part.items[0]);
    }
    fn paired(ctx: *anyopaque, token: *const df.Token, value: Pair.Output) !void {
        if (value[0] != value[1]) return error.Unpaired;
        try accept(ctx, token, value[0]);
    }
};

fn feed(input: *df.Target(usize)) !void {
    for (0..n) |i| try input.sendTimeout(io, i, limit);
    input.complete();
}

fn pipeline(count: usize, callback: Transform.Callback, filter: ?*const fn (usize) bool, discard: bool) !void {
    var state: Sequence = .{ .stride = if (discard or callback == twice) 2 else 1 };
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const first = try Transform.init(&g, .{}, callback, &state);
    var last = first;
    for (1..count) |_| {
        const next = try Transform.init(&g, .{}, identity, &state);
        _ = try last.output.linkTo(&next.input, .{ .propagate_completion = true });
        last = next;
    }
    const sink = try Action.init(&g, .{ .capacity = n }, Sequence.accept, &state);
    _ = try last.output.linkTo(&sink.input, .{ .filter = filter, .propagate_completion = true });
    const drop = if (discard) try df.NullTarget(usize).init(&g) else null;
    if (drop) |d| _ = try last.output.linkTo(&d.input, .{});
    try feed(&first.input);
    try sink.node.completion.waitTimeout(io, limit);
    try t.expectEqual(if (discard) @as(usize, n / 2) else n, state.count);
    if (drop) |d| try t.expectEqual(n / 2, d.node.metrics().dropped);
}

test "SimpleNetworkTests.TransformToAction" {
    try pipeline(1, twice, null, false);
}
test "SimpleNetworkTests.TransformThroughFilterToAction" {
    try pipeline(1, identity, all, false);
}
test "SimpleNetworkTests.TransformThroughDiscardingFilterToAction" {
    try pipeline(1, identity, even, true);
}
test "SimpleNetworkTests.TenTransformsToAction" {
    try pipeline(10, identity, null, false);
}

fn batches(with_source: bool, greedy: bool) !void {
    var state: Sequence = .{};
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try Batch.init(&g, .{ .greedy = greedy });
    const sink = try df.ActionBlock(Batch.Output).init(&g, .{}, Sequence.batch, &state);
    _ = try b.output.linkTo(&sink.input, .{ .propagate_completion = true });
    if (with_source) {
        const source = try Buffer.init(&g, .{});
        _ = try source.output.linkTo(&b.input, .{ .propagate_completion = true });
        try feed(&source.input);
    } else try feed(&b.input);
    try sink.node.completion.waitTimeout(io, limit);
    try t.expectEqual(n, state.count);
}

test "SimpleNetworkTests.BatchGreedyToAction" {
    try batches(false, true);
}
test "SimpleNetworkTests.BufferBlocksToBatchNonGreedyToAction" {
    // The original fixture uses the greedy default despite its name. Exercise both.
    try batches(true, true);
    try batches(true, false);
}

test "SimpleNetworkTests.WriteOnceToAction" {
    var state: Sequence = .{ .initial = 1, .stride = 0 };
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const sink = try Action.init(&g, .{ .capacity = n }, Sequence.accept, &state);
    for (0..n) |_| {
        const src = try df.WriteOnceBlock(usize).init(&g, .{});
        _ = try src.output.linkTo(&sink.input, .{});
        try src.input.post(1);
        try src.node.completion.waitTimeout(io, limit);
    }
    sink.node.complete();
    try sink.node.completion.waitTimeout(io, limit);
    try t.expectEqual(n, state.count);
}

test "SimpleNetworkTests.BatchedJoinToAction" {
    var state: Sequence = .{};
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try Mixed.init(&g, .{});
    const sink = try df.ActionBlock(Mixed.Output).init(&g, .{}, Sequence.mixed, &state);
    _ = try b.output.linkTo(&sink.input, .{ .propagate_completion = true });
    for (0..n) |i| {
        const input = if (i % 2 == 0) &b.inputs[0] else &b.inputs[1];
        try input.sendTimeout(io, i, limit);
    }
    b.inputs[0].complete();
    b.inputs[1].complete();
    try sink.node.completion.waitTimeout(io, limit);
    try t.expectEqual(n, state.count);
}

test "SimpleNetworkTests.BroadcastToActions" {
    var states = [_]Sequence{ .{}, .{} };
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const src = try df.BroadcastBlock(usize).init(&g, .{});
    var sinks: [2]*Action = undefined;
    for (&sinks, &states) |*slot, *state| {
        slot.* = try Action.init(&g, .{ .capacity = n }, Sequence.accept, state);
        _ = try src.output.linkTo(&slot.*.input, .{ .propagate_completion = true });
    }
    try feed(&src.input);
    for (sinks, &states) |sink, *state| {
        try sink.node.completion.waitTimeout(io, limit);
        try t.expectEqual(n, state.count);
    }
}

test "SimpleNetworkTests.TransformManyEnumerableToAction" {
    var state: Sequence = .{ .stride = 0, .initial = 1 };
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const src = try df.TransformManyBlock(usize, usize).init(&g, .{}, repeat, &state);
    const sink = try Action.init(&g, .{}, Sequence.accept, &state);
    _ = try src.output.linkTo(&sink.input, .{ .propagate_completion = true });
    try feed(&src.input);
    try sink.node.completion.waitTimeout(io, limit);
    try t.expectEqual(n, state.count);
}

test "SimpleNetworkTests.ActionPingPong" {
    const Peer = struct {
        other: *Action = undefined,
        done: std.Io.Event = .unset,
        fn play(ctx: *anyopaque, _: *const df.Token, v: usize) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (v >= n) self.done.set(io) else try self.other.input.post(v + 1);
        }
    };
    var a: Peer = .{};
    var b: Peer = .{};
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    a.other = try Action.init(&g, .{}, Peer.play, &b);
    b.other = try Action.init(&g, .{}, Peer.play, &a);
    try b.other.input.post(0);
    try a.done.waitTimeout(io, limit);
    try t.expectEqual(n / 2 + 1, b.other.node.metrics().accepted);
    try t.expectEqual(n / 2, a.other.node.metrics().accepted);
}

// DIFF: cap the return edge rather than stopping from inside the callback.
test "SimpleNetworkTests.TransformPingPong" {
    var ctx: u8 = 0;
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const a = try Transform.init(&g, .{}, identity, &ctx);
    const b = try Transform.init(&g, .{}, identity, &ctx);
    _ = try a.output.linkTo(&b.input, .{ .propagate_completion = true });
    _ = try b.output.linkTo(&a.input, .{ .max_messages = n - 1 });
    try a.input.post(0);
    try t.expectEqual(0, try b.output.receiveTimeout(io, limit));
    a.node.complete();
    try b.node.completion.waitTimeout(io, limit);
    try t.expectEqual(n, a.node.metrics().accepted);
    try t.expectEqual(n, b.node.metrics().delivered);
}

test "SimpleNetworkTests.BuffersToNonGreedyJoinToAction" {
    var state: Sequence = .{};
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const a = try Buffer.init(&g, .{});
    const b = try df.BufferBlock(u32).init(&g, .{});
    const j = try Pair.init(&g, .{ .greedy = false });
    _ = try a.output.linkTo(&j.inputs[0], .{ .propagate_completion = true });
    _ = try b.output.linkTo(&j.inputs[1], .{ .propagate_completion = true });
    const sink = try df.ActionBlock(Pair.Output).init(&g, .{}, Sequence.paired, &state);
    _ = try j.output.linkTo(&sink.input, .{ .propagate_completion = true });
    for (0..n) |i| {
        try a.input.sendTimeout(io, i, limit);
        try b.input.sendTimeout(io, @intCast(i), limit);
    }
    a.node.complete();
    b.node.complete();
    try sink.node.completion.waitTimeout(io, limit);
    try t.expectEqual(n, state.count);
}
