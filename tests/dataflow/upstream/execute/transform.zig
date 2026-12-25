const std = @import("std");
const df = @import("zigui_dataflow");
const t = std.testing;
const io = t.io;
const limit: std.Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } };

const Identity = struct {
    fn run(_: *anyopaque, _: *const df.Token, value: u32) anyerror!u32 {
        return value;
    }
    fn double(_: *anyopaque, _: *const df.Token, value: u32) anyerror!u32 {
        return value * 2;
    }
};
const AsyncState = struct {
    fn run(_: *anyopaque, _: *const df.Token, value: u32) anyerror!u32 {
        return value;
    }
    fn start(ctx: *anyopaque, token: *const df.Token, value: u32) std.Io.ConcurrentError!df.TransformBlock(u32, u32).Future {
        return io.concurrent(run, .{ ctx, token, value });
    }
};

const ReverseState = struct {
    zero_started: std.Io.Event = .unset,
    release_zero: std.Io.Event = .unset,
    fn run(ctx: *anyopaque, _: *const df.Token, value: u32) anyerror!u32 {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (value == 0) {
            self.zero_started.set(io);
            try self.release_zero.waitTimeout(io, limit);
        }
        return value;
    }
    fn start(ctx: *anyopaque, token: *const df.Token, value: u32) std.Io.ConcurrentError!df.TransformBlock(u32, u32).Future {
        return io.concurrent(run, .{ ctx, token, value });
    }
};

// DIFF: invalid constructor options are the public Zig equivalent of argument validation.
test "TransformBlockTests.TestArgumentExceptions" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    var ctx: u8 = 0;
    try t.expectError(error.InvalidOptions, df.TransformBlock(u32, u32).init(&g, .{ .capacity = 0 }, Identity.run, &ctx));
}

test "TransformBlockTests.TestOfferMessage" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    var ctx: u8 = 0;
    const direct = try df.TransformBlock(u32, u32).init(&g, .{}, Identity.run, &ctx);
    try direct.input.post(1);
    try t.expectEqual(1, try direct.output.receive(io));
    direct.node.complete();
    try direct.node.completion.waitTimeout(io, limit);
    const source = try df.BufferBlock(u32).init(&g, .{});
    const linked = try df.TransformBlock(u32, u32).init(&g, .{}, Identity.run, &ctx);
    _ = try source.output.linkTo(&linked.input, .{ .propagate_completion = true });
    try source.input.post(2);
    source.input.complete();
    try t.expectEqual(2, try linked.output.receive(io));
    try linked.node.completion.waitTimeout(io, limit);
}

test "TransformBlockTests.TestCtor" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    var ctx: u8 = 0;
    const a = try df.TransformBlock(u32, u32).init(&g, .{}, Identity.run, &ctx);
    try t.expectEqual(0, a.input.node.counters.accepted);
    try t.expect(!a.node.completion.finished());
    try t.expectError(error.InvalidOptions, df.TransformBlock(u32, u32).init(&g, .{ .capacity = 0 }, Identity.run, &ctx));
}

test "TransformBlockTests.TestPost" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    var ctx: u8 = 0;
    const a = try df.TransformBlock(u32, u32).init(&g, .{}, Identity.run, &ctx);
    try a.input.post(0);
    try t.expectEqual(0, try a.output.receive(io));
    a.node.complete();
    try t.expectError(error.Closed, a.input.post(0));
    try a.node.completion.waitTimeout(io, limit);
}

test "TransformBlockTests.TestCompletionTask" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    var ctx: u8 = 0;
    const a = try df.TransformBlock(u32, u32).init(&g, .{}, Identity.run, &ctx);
    try a.input.post(1);
    a.node.complete();
    try t.expectEqual(1, try a.output.receive(io));
    try a.node.completion.waitTimeout(io, limit);
}

test "TransformBlockTests.TestLinkToOptions" {
    for ([_]bool{ true, false }) |append| {
        var g = df.Graph.init(t.allocator, io);
        defer g.deinit();
        var ctx: u8 = 0;
        const source = try df.TransformBlock(u32, u32).init(&g, .{ .capacity = 4 }, Identity.run, &ctx);
        const one = try df.BufferBlock(u32).init(&g, .{ .capacity = 2 });
        const two = try df.BufferBlock(u32).init(&g, .{ .capacity = 2 });
        _ = try source.output.linkTo(&one.input, .{ .max_messages = 1, .append = append });
        _ = try source.output.linkTo(&two.input, .{ .max_messages = 1, .append = append });
        try source.input.post(0);
        source.input.complete();
        try source.node.completion.waitTimeout(io, limit);
        if (append) {
            try t.expectEqual(0, one.output.tryReceive().?);
            try t.expect(two.output.tryReceive() == null);
        } else {
            try t.expectEqual(0, two.output.tryReceive().?);
            try t.expect(one.output.tryReceive() == null);
        }
    }
}

test "TransformBlockTests.TestReceives" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    var ctx: u8 = 0;
    const b = try df.TransformBlock(u32, u32).init(&g, .{ .capacity = 8 }, Identity.run, &ctx);
    for (0..5) |i| try b.input.post(@intCast(i));
    for (0..5) |i| try t.expectEqual(i, try b.output.receive(io));
    try t.expect(b.output.tryReceive() == null);
}

// A closing edge declares its delivery budget explicitly.
test "TransformBlockTests.TestCircularLinking" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    var ctx: u8 = 0;
    const b = try df.TransformBlock(u32, u32).init(&g, .{}, Identity.run, &ctx);
    _ = try b.output.linkTo(&b.input, .{ .max_messages = 31 });
    try b.input.post(42);
    try t.expectEqual(42, try b.output.receiveTimeout(io, limit));
    b.node.complete();
    try b.node.completion.waitTimeout(io, limit);
    try t.expectEqual(32, b.node.metrics().accepted);
}

test "TransformBlockTests.TestProducerConsumer" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    var ctx: u8 = 0;
    const b = try df.TransformBlock(u32, u32).init(&g, .{ .capacity = 128 }, Identity.run, &ctx);
    for (0..100) |i| try b.input.post(@intCast(i));
    b.input.complete();
    for (0..100) |i| try t.expectEqual(i, try b.output.receive(io));
    try b.node.completion.waitTimeout(io, limit);
}

// DIFF: output is bounded and unread outputs prevent graceful completion; this covers bounded admission and shutdown.
test "TransformBlockTests.TestMessagePostponement" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    var ctx: u8 = 0;
    const b = try df.TransformBlock(u32, u32).init(&g, .{ .capacity = 2 }, Identity.run, &ctx);
    try b.input.post(0);
    try b.input.post(1);
    try t.expectError(error.Full, b.input.post(2));
    try t.expectEqual(0, try b.output.receive(io));
    try t.expectEqual(1, try b.output.receive(io));
    b.input.complete();
    try b.node.completion.waitTimeout(io, limit);
}

// DIFF: Zig's public output reservation API directly covers reserve/release/consume behavior.
test "TransformBlockTests.TestReserveReleaseConsume" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    var ctx: u8 = 0;
    const a = try df.TransformBlock(u32, u32).init(&g, .{}, Identity.run, &ctx);
    var ready: std.Io.Event = .unset;
    g.trace = .{ .context = &ready, .record = struct {
        fn event(raw: *anyopaque, _: usize, kind: df.Trace.Event) void {
            const e: *std.Io.Event = @ptrCast(@alignCast(raw));
            if (kind == .returned) e.set(io);
        }
    }.event };
    try a.input.post(1);
    try ready.waitTimeout(io, limit);
    const held = a.output.reserve().?;
    held.release();
    try t.expectError(error.InvalidReservation, held.consume());
    const next = a.output.reserve().?;
    try t.expectEqual(1, try next.consume());
    try t.expect(a.output.tryReceive() == null);
}

test "TransformBlockTests.TestCountZeroAtCompletion" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    var ctx: u8 = 0;
    const b = try df.TransformBlock(u32, u32).init(&g, .{}, Identity.run, &ctx);
    try b.input.post(1);
    g.cancel();
    try t.expectError(error.Canceled, b.node.completion.waitTimeout(io, limit));
    try t.expect(b.output.tryReceive() == null);
}

test "TransformBlockTests.TestInputCount" {
    const Block = df.TransformBlock(u32, u32);
    for ([_]bool{ false, true }) |async_callback| {
        var state: ReverseState = .{};
        var g = df.Graph.init(t.allocator, io);
        defer g.deinit();
        defer state.release_zero.set(io);
        const b = if (async_callback)
            try Block.initAsync(&g, .{}, ReverseState.start, &state)
        else
            try Block.init(&g, .{}, ReverseState.run, &state);
        try b.input.post(0);
        try b.input.post(1);
        try state.zero_started.waitTimeout(io, limit);
        try t.expectEqual(1, b.node.metrics().queued);
        state.release_zero.set(io);
        try t.expectEqual(0, try b.output.receive(io));
        try t.expectEqual(1, try b.output.receive(io));
        try t.expectEqual(0, b.node.metrics().queued);
    }
}

test "TransformBlockTests.TestCount" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    var ctx: u8 = 0;
    const b = try df.TransformBlock(u32, u32).init(&g, .{ .capacity = 16 }, Identity.run, &ctx);
    for (1..11) |i| try b.input.post(@intCast(i));
    for (1..11) |i| {
        try t.expectEqual(i, try b.output.receive(io));
        try t.expectEqual(i, b.node.metrics().delivered);
    }
    b.input.complete();
    try b.node.completion.waitTimeout(io, limit);
}

test "TransformBlockTests.TestChainedSendReceive" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    var ctx: [4]u8 = undefined;
    var blocks: [4]*df.TransformBlock(u32, u32) = undefined;
    for (&blocks, 0..) |*slot, i| slot.* = try df.TransformBlock(u32, u32).init(&g, .{}, Identity.double, &ctx[i]);
    for (0..3) |i| _ = try blocks[i].output.linkTo(&blocks[i + 1].input, .{});
    try blocks[0].input.post(3);
    try t.expectEqual(48, try blocks[3].output.receive(io));
}

test "TransformBlockTests.TestSendAllThenReceive" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    var ctx: [4]u8 = undefined;
    var blocks: [4]*df.TransformBlock(u32, u32) = undefined;
    for (&blocks, 0..) |*slot, i| slot.* = try df.TransformBlock(u32, u32).init(&g, .{ .capacity = 10 }, Identity.double, &ctx[i]);
    for (0..3) |i| _ = try blocks[i].output.linkTo(&blocks[i + 1].input, .{});
    for (0..10) |i| try blocks[0].input.post(@intCast(i));
    for (0..10) |i| try t.expectEqual(i * 16, try blocks[3].output.receive(io));
}

test "TransformBlockTests.TestPrecanceled" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    var ctx: u8 = 0;
    const b = try df.TransformBlock(u32, u32).init(&g, .{ .initially_canceled = true }, Identity.run, &ctx);
    try t.expectError(error.Closed, b.input.post(42));
    try t.expectError(error.Canceled, b.node.completion.waitTimeout(io, limit));
    try t.expect(b.output.tryReceive() == null);
}

test "TransformBlockTests.TestExceptions" {
    const State = struct {
        fn run(_: *anyopaque, _: *const df.Token, _: u32) anyerror!u32 {
            return error.BadSample;
        }
    };
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    var ctx: u8 = 0;
    const b = try df.TransformBlock(u32, u32).init(&g, .{}, State.run, &ctx);
    try b.input.post(1);
    try t.expectError(error.Faulted, b.node.completion.waitTimeout(io, limit));
    try t.expectEqual(error.BadSample, b.node.completion.cause().?);
}

test "TransformBlockTests.TestFaultingAndCancellation" {
    for ([_]bool{ true, false }) |fault| {
        var g = df.Graph.init(t.allocator, io);
        defer g.deinit();
        var ctx: u8 = 0;
        const b = try df.TransformBlock(u32, u32).init(&g, .{}, Identity.run, &ctx);
        try b.input.post(0);
        try t.expectEqual(0, try b.output.receive(io));
        if (fault) b.node.fault(error.BadSample) else g.cancel();
        try t.expectError(if (fault) error.Faulted else error.Canceled, b.node.completion.waitTimeout(io, limit));
    }
}

test "TransformBlockTests.TestCancellationExceptionsIgnored" {
    const State = struct {
        fn run(_: *anyopaque, _: *const df.Token, value: u32) anyerror!u32 {
            if (value == 0) return error.Canceled;
            return value;
        }
    };
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    var ctx: u8 = 0;
    const b = try df.TransformBlock(u32, u32).init(&g, .{ .capacity = 2 }, State.run, &ctx);
    try b.input.post(0);
    try b.input.post(1);
    try t.expectEqual(1, try b.output.receive(io));
    b.node.complete();
    try b.node.completion.waitTimeout(io, limit);
    try t.expect(b.output.tryReceive() == null);
}
// DIFF: the one-to-one block cannot skip by returning a null task. A filtered edge and a discard target can.
test "TransformBlockTests.TestNullTasksIgnored" {
    const Odd = struct {
        fn keep(v: u32) bool {
            return v % 2 != 0;
        }
    };
    for ([_]usize{ 4, 1, 2 }) |workers| {
        var g = df.Graph.init(t.allocator, io);
        defer g.deinit();
        const a = try df.TransformBlock(u32, u32).initAsync(&g, .{ .capacity = 100, .max_concurrency = workers }, AsyncState.start, &g);
        const sink = try df.BufferBlock(u32).init(&g, .{ .capacity = 50 });
        const drop = try df.NullTarget(u32).init(&g);
        _ = try a.output.linkTo(&sink.input, .{ .filter = Odd.keep });
        _ = try a.output.linkTo(&drop.input, .{});
        for (0..100) |i| try a.input.post(@intCast(i));
        a.node.complete();
        try a.node.completion.waitTimeout(io, limit);
        for (0..50) |i| try t.expectEqual(i * 2 + 1, sink.output.tryReceive().?);
        try t.expectEqual(50, drop.node.metrics().dropped);
    }
}
// DIFF: initAsync awaits a future; init can pass a future through as a value. There is no overload inference.
test "TransformBlockTests.TestCtorOverloading" {
    const Block = df.TransformBlock(u32, u32);
    const ReturnFuture = struct {
        fn wrap(ctx: *anyopaque, token: *const df.Token, v: u32) anyerror!Block.Future {
            return AsyncState.start(ctx, token, v);
        }
    };
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const direct = try Block.initAsync(&g, .{}, AsyncState.start, &g);
    const wrapped = try df.TransformBlock(u32, Block.Future).init(&g, .{}, ReturnFuture.wrap, &g);
    try direct.input.post(42);
    try t.expectEqual(42, try direct.output.receive(io));
    try wrapped.input.post(43);
    var task = try wrapped.output.receive(io);
    try t.expectEqual(43, try task.await(io));
}
test "TransformBlockTests.TestFaultyLinkedTarget" {
    const Failure = struct {
        fn fail(_: *anyopaque, _: u32) !void {
            return error.BadCast;
        }
    };
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const src = try df.TransformBlock(u32, u32).init(&g, .{}, Identity.run, &g);
    const sink = try df.CustomTarget(u32).init(&g, Failure.fail, &g);
    _ = try src.output.linkTo(&sink.input, .{});
    try src.input.post(42);
    src.node.complete();
    try t.expectError(error.Faulted, sink.node.completion.waitTimeout(io, limit));
    try t.expectEqual(error.BadCast, sink.node.completion.cause().?);
    try t.expectError(error.Faulted, src.node.completion.waitTimeout(io, limit));
    try t.expectEqual(error.BadCast, src.node.completion.cause().?);
}

test "TransformBlockTests.TestOrdering_Sync_OrderedEnabled#1" {
    try ordering(true, null, 1, null);
}
test "TransformBlockTests.TestOrdering_Sync_OrderedEnabled#2" {
    try ordering(true, null, 2, null);
}
// DIFF: four workers stand in for unlimited parallelism.
test "TransformBlockTests.TestOrdering_Sync_OrderedEnabled#3" {
    try ordering(true, null, null, null);
}
test "TransformBlockTests.TestOrdering_Sync_OrderedEnabled#4" {
    try ordering(true, 1, 1, null);
}
test "TransformBlockTests.TestOrdering_Sync_OrderedEnabled#5" {
    try ordering(true, 1, 2, null);
}
// DIFF: four workers replace unbounded parallelism.
test "TransformBlockTests.TestOrdering_Sync_OrderedEnabled#6" {
    try ordering(true, 1, null, null);
}
test "TransformBlockTests.TestOrdering_Sync_OrderedEnabled#7" {
    try ordering(true, 2, 2, true);
}
test "TransformBlockTests.TestOrdering_Sync_OrderedEnabled#8" {
    try ordering(true, 2, 1, false);
}
test "TransformBlockTests.TestOrdering_Async_OrderedEnabled#1" {
    try ordering(false, null, 1, null);
}
test "TransformBlockTests.TestOrdering_Async_OrderedEnabled#2" {
    try ordering(false, null, 2, null);
}
// DIFF: four workers stand in for unlimited parallelism.
test "TransformBlockTests.TestOrdering_Async_OrderedEnabled#3" {
    try ordering(false, null, null, null);
}
test "TransformBlockTests.TestOrdering_Async_OrderedEnabled#4" {
    try ordering(false, 1, 1, null);
}
test "TransformBlockTests.TestOrdering_Async_OrderedEnabled#5" {
    try ordering(false, 1, 2, null);
}
// DIFF: four workers replace unbounded parallelism.
test "TransformBlockTests.TestOrdering_Async_OrderedEnabled#6" {
    try ordering(false, 1, null, null);
}
test "TransformBlockTests.TestOrdering_Async_OrderedEnabled#7" {
    try ordering(false, 2, 2, true);
}
test "TransformBlockTests.TestOrdering_Async_OrderedEnabled#8" {
    try ordering(false, 2, 1, false);
}

fn ordering(sync: bool, mmpt: ?usize, dop: ?usize, ensure: ?bool) !void {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    var ctx: u8 = 0;
    var options = df.Options{ .capacity = 1000, .max_concurrency = dop orelse 4, .max_messages_per_task = mmpt };
    if (ensure) |ordered| options.ensure_ordered = ordered;
    const b = if (sync)
        try df.TransformBlock(u32, u32).init(&g, options, Identity.run, &ctx)
    else
        try df.TransformBlock(u32, u32).initAsync(&g, options, AsyncState.start, &ctx);
    for (0..1000) |i| try b.input.post(@intCast(i));
    for (0..1000) |i| try t.expectEqual(i, try b.output.receive(io));
    b.input.complete();
    try b.node.completion.waitTimeout(io, limit);
}

// DIFF: deterministic two-worker reversal rather than the CLR scheduler.
test "TransformBlockTests.TestOrdering_Async_OrderedDisabled" {
    try reversed(true);
}
test "TransformBlockTests.TestOrdering_Sync_OrderedDisabled" {
    try reversed(false);
}
fn reversed(comptime use_future: bool) !void {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    var state: ReverseState = .{};
    defer state.release_zero.set(io);
    const opts: df.Options = .{ .capacity = 2, .max_concurrency = 2, .ensure_ordered = false };
    const Block = df.TransformBlock(u32, u32);
    const b = if (use_future) try Block.initAsync(&g, opts, ReverseState.start, &state) else try Block.init(&g, opts, ReverseState.run, &state);
    try b.input.post(0);
    try b.input.post(1);
    try state.zero_started.waitTimeout(io, limit);
    try t.expectEqual(1, try b.output.receive(io));
    state.release_zero.set(io);
    try t.expectEqual(0, try b.output.receive(io));
    b.input.complete();
    try b.node.completion.waitTimeout(io, limit);
}
