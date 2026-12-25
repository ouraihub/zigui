const std = @import("std");
const df = @import("zigui_dataflow");
const t = std.testing;
const io = t.io;
const limit: std.Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } };

const Noop = struct {
    fn run(_: *anyopaque, _: *const df.Token, _: u32) anyerror!void {}
};
const Count = struct {
    value: std.atomic.Value(usize) = .init(0),
    fn run(ctx: *anyopaque, _: *const df.Token, _: u32) anyerror!void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        _ = self.value.fetchAdd(1, .monotonic);
    }
};
const Ordered = struct {
    next: usize = 0,
    fn run(ctx: *anyopaque, _: *const df.Token, value: u32) anyerror!void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        try t.expectEqual(self.next, value);
        self.next += 1;
    }
};
const Gate = struct {
    started: std.Io.Event = .unset,
    release: std.Io.Event = .unset,
    calls: std.atomic.Value(usize) = .init(0),
    fn run(ctx: *anyopaque, token: *const df.Token, _: u32) anyerror!void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (self.calls.fetchAdd(1, .monotonic) + 1 == 2) self.started.set(io);
        try self.release.waitTimeout(io, limit);
        try token.check();
    }
};
const Sum = struct {
    value: std.atomic.Value(u32) = .init(0),
    fn run(ctx: *anyopaque, _: *const df.Token, value: u32) anyerror!void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        _ = self.value.fetchAdd(value, .monotonic);
    }
};

const InputState = struct {
    started: std.Io.Event = .unset,
    release: std.Io.Event = .unset,
    calls: std.atomic.Value(usize) = .init(0),
    fn run(ctx: *anyopaque, _: *const df.Token, _: u32) anyerror!void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (self.calls.fetchAdd(1, .monotonic) == 0) {
            self.started.set(io);
            try self.release.waitTimeout(io, limit);
        }
    }
};

const SchedulerState = struct {
    starts: usize = 0,
    fn spawn(ctx: *anyopaque, run: *const fn (*anyopaque) void, arg: *anyopaque) df.InitError!std.Thread {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.starts += 1;
        return std.Thread.spawn(.{}, struct {
            fn start(f: *const fn (*anyopaque) void, p: *anyopaque) void {
                f(p);
            }
        }.start, .{ run, arg });
    }
    fn fail(_: *anyopaque, _: *const fn (*anyopaque) void, _: *anyopaque) df.InitError!std.Thread {
        return error.ConcurrencyUnavailable;
    }
};

test "ActionBlockTests.TestOfferMessage" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    var sum: Sum = .{};
    const direct = try df.ActionBlock(u32).init(&g, .{}, Sum.run, &sum);
    try t.expectError(error.InvalidHeader, direct.input.offerMessage(.{}, 0, null, false));
    try t.expectEqual(df.Offer.accepted, try direct.input.offerMessage(.{ .id = 1 }, 1, null, false));
    direct.node.complete();
    try direct.node.completion.waitTimeout(io, limit);
    try t.expectEqual(1, sum.value.load(.acquire));
    const source = try df.BufferBlock(u32).init(&g, .{});
    const linked = try df.ActionBlock(u32).init(&g, .{}, Sum.run, &sum);
    _ = try source.output.linkTo(&linked.input, .{ .propagate_completion = true });
    try source.input.post(2);
    source.input.complete();
    try linked.node.completion.waitTimeout(io, limit);
    try t.expectEqual(3, sum.value.load(.acquire));
}

test "ActionBlockTests.TestPost" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    var ctx: u8 = 0;
    const a = try df.ActionBlock(u32).init(&g, .{}, Noop.run, &ctx);
    try a.input.post(0);
    a.node.complete();
    try t.expectError(error.Closed, a.input.post(0));
    try a.node.completion.waitTimeout(io, limit);
}

test "ActionBlockTests.TestCompletionTask" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    var ctx: u8 = 0;
    const a = try df.ActionBlock(u32).init(&g, .{}, Noop.run, &ctx);
    try a.input.post(1);
    a.node.complete();
    try a.node.completion.waitTimeout(io, limit);
    try t.expectEqual(df.Status.completed, a.node.completion.status());
}

test "ActionBlockTests.TestCtor" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    var ctx: u8 = 0;
    _ = try df.ActionBlock(u32).init(&g, .{ .max_concurrency = 2, .capacity = 4 }, Noop.run, &ctx);
    try t.expectError(error.InvalidOptions, df.ActionBlock(u32).init(&g, .{ .capacity = 0 }, Noop.run, &ctx));
}

test "ActionBlockTests.TestBasicMessageProcessing" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    var state: Count = .{};
    const a = try df.ActionBlock(u32).init(&g, .{ .capacity = 32 }, Count.run, &state);
    for (0..26) |i| try a.input.post(@intCast(i));
    a.node.complete();
    try a.node.completion.waitTimeout(io, limit);
    try t.expectEqual(26, state.value.load(.acquire));
}

// DIFF: Zig Scheduler reports worker creation rather than TaskScheduler.Current identity.
test "ActionBlockTests.TestSchedulerUsage" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    var scheduler_state: SchedulerState = .{};
    var ctx: u8 = 0;
    const opts: df.Options = .{ .scheduler = .{ .context = &scheduler_state, .spawn = SchedulerState.spawn } };
    const a = try df.ActionBlock(u32).init(&g, opts, Noop.run, &ctx);
    try a.input.post(1);
    a.node.complete();
    try a.node.completion.waitTimeout(io, limit);
    try t.expectEqual(1, scheduler_state.starts);
}

// DIFF: Zig exposes queued work through node.metrics().queued instead of InputCount.
test "ActionBlockTests.TestInputCount" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    var state: InputState = .{};
    const a = try df.ActionBlock(u32).init(&g, .{ .capacity = 2 }, InputState.run, &state);
    try a.input.post(1);
    try state.started.waitTimeout(io, limit);
    try a.input.post(2);
    try t.expectEqual(1, a.node.metrics().queued);
    state.release.set(io);
    a.node.complete();
    try a.node.completion.waitTimeout(io, limit);
}

test "ActionBlockTests.TestOrderMaintained" {
    var state: Ordered = .{};
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const a = try df.ActionBlock(u32).init(&g, .{ .capacity = 128 }, Ordered.run, &state);
    for (0..100) |i| try a.input.post(@intCast(i));
    a.node.complete();
    try a.node.completion.waitTimeout(io, limit);
    try t.expectEqual(100, state.next);
}

// DIFF: send waits for actual capacity; no guarantee of registration order between senders.
test "ActionBlockTests.TestNonGreedy" {
    var gate: InputState = .{};
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    defer gate.release.set(io);
    const a = try df.ActionBlock(u32).init(&g, .{ .capacity = 1 }, InputState.run, &gate);
    try a.input.post(0);
    try gate.started.waitTimeout(io, limit);
    try t.expectError(error.Full, a.input.post(1));
    var pending = try io.concurrent(df.Target(u32).sendTimeout, .{ &a.input, io, 1, limit });
    defer pending.cancel(io) catch {};
    try t.expectEqual(1, a.node.metrics().accepted);
    gate.release.set(io);
    try pending.await(io);
    a.node.complete();
    try a.node.completion.waitTimeout(io, limit);
    try t.expectEqual(2, gate.calls.load(.acquire));
}

test "ActionBlockTests.TestConsumeToAccept" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    var sum: Sum = .{};
    const source = try df.BroadcastBlock(u32).initClone(&g, .{}, struct {
        fn twice(v: u32) u32 {
            return v * 2;
        }
    }.twice);
    const target = try df.ActionBlock(u32).init(&g, .{ .capacity = 128 }, Sum.run, &sum);
    _ = try source.output.linkTo(&target.input, .{ .propagate_completion = true });
    for (1..101) |i| try source.input.post(@intCast(i));
    source.input.complete();
    try target.node.completion.waitTimeout(io, limit);
    try t.expectEqual(10100, sum.value.load(.acquire));
}

test "ActionBlockTests.TestOperationCanceledExceptionsIgnored" {
    const State = struct {
        value: std.atomic.Value(usize) = .init(0),
        fn run(ctx: *anyopaque, _: *const df.Token, value: u32) anyerror!void {
            if (value % 2 == 0) return error.Canceled;
            const self: *@This() = @ptrCast(@alignCast(ctx));
            _ = self.value.fetchAdd(1, .monotonic);
        }
    };
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    var state: State = .{};
    const a = try df.ActionBlock(u32).init(&g, .{ .capacity = 10 }, State.run, &state);
    try a.input.post(1);
    try a.input.post(0);
    a.node.complete();
    try a.node.completion.waitTimeout(io, limit);
    try t.expectEqual(df.Status.completed, a.node.completion.status());
    try t.expectEqual(1, state.value.load(.acquire));
}

test "ActionBlockTests.TestPrecanceledToken" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    var ctx: u8 = 0;
    const a = try df.ActionBlock(u32).init(&g, .{ .initially_canceled = true }, Noop.run, &ctx);
    try t.expectError(error.Closed, a.input.post(42));
    try t.expectError(error.Canceled, a.node.completion.waitTimeout(io, limit));
}

test "ActionBlockTests.TestFault" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    var ctx: u8 = 0;
    const a = try df.ActionBlock(u32).init(&g, .{}, Noop.run, &ctx);
    a.node.fault(error.BadSample);
    try t.expectError(error.Faulted, a.node.completion.waitTimeout(io, limit));
    try t.expectEqual(error.BadSample, a.node.completion.cause().?);
}

test "ActionBlockTests.TestFaulting" {
    const State = struct {
        fn run(_: *anyopaque, _: *const df.Token, _: u32) anyerror!void {
            return error.BadSample;
        }
    };
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    var ctx: u8 = 0;
    const a = try df.ActionBlock(u32).init(&g, .{}, State.run, &ctx);
    try a.input.post(0);
    try t.expectError(error.Faulted, a.node.completion.waitTimeout(io, limit));
    try t.expectError(error.Closed, a.input.post(1));
}

// DIFF: an explicit completed future replaces a null Task on even inputs.
test "ActionBlockTests.TestNullReturnedTasks" {
    const Body = struct {
        fn start(raw: *anyopaque, token: *const df.Token, v: u32) std.Io.ConcurrentError!df.ActionBlock(u32).Future {
            if (v % 2 == 0) return .{ .any_future = null, .result = {} };
            return io.concurrent(Sum.run, .{ raw, token, v });
        }
    };
    var sum: Sum = .{};
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const a = try df.ActionBlock(u32).initAsync(&g, .{}, Body.start, &sum);
    for (0..10) |i| try a.input.post(@intCast(i));
    a.node.complete();
    try a.node.completion.waitTimeout(io, limit);
    try t.expectEqual(25, sum.value.load(.acquire));
}
test "ActionBlockTests.TestExceptionDataStorage" {
    const Failure = struct {
        fn run(_: *anyopaque, _: *const df.Token, _: u32) !void {
            return error.Format;
        }
    };
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const a = try df.ActionBlock(u32).init(&g, .{}, Failure.run, &g);
    try t.expect(a.failedInput() == null);
    try a.input.post(42);
    try t.expectError(error.Faulted, a.node.completion.waitTimeout(io, limit));
    try t.expectEqualSlices(anyerror, &.{error.Format}, a.node.completion.errors());
    try t.expectEqual(42, a.failedInput().?);
}

// DIFF: Zig scheduler startup reports its native spawn error directly instead of TaskSchedulerException.
test "ActionBlockTests.TestFaultyScheduler" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    var scheduler_state: SchedulerState = .{};
    var ctx: u8 = 0;
    const opts: df.Options = .{ .scheduler = .{ .context = &scheduler_state, .spawn = SchedulerState.fail } };
    try t.expectError(error.ConcurrencyUnavailable, df.ActionBlock(u32).init(&g, opts, Noop.run, &ctx));
}

test "ActionBlockTests.TestParallelExecution" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    var gate: Gate = .{};
    const a = try df.ActionBlock(u32).init(&g, .{ .capacity = 8, .max_concurrency = 2 }, Gate.run, &gate);
    try a.input.post(0);
    try a.input.post(1);
    try gate.started.waitTimeout(io, limit);
    gate.release.set(io);
    a.node.complete();
    try a.node.completion.waitTimeout(io, limit);
    try t.expectEqual(2, gate.calls.load(.acquire));
}

test "ActionBlockTests.TestReleasingOfPostponedMessages" {
    var gate: InputState = .{};
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    defer gate.release.set(io);
    const a = try df.ActionBlock(u32).init(&g, .{ .capacity = 1 }, InputState.run, &gate);
    try a.input.post(0);
    try gate.started.waitTimeout(io, limit);
    var sends: [10]std.Io.Future((df.SendError || error{Timeout})!void) = undefined;
    var started: usize = 0;
    defer for (sends[0..started]) |*s| {
        s.cancel(io) catch {};
    };
    for (&sends, 0..) |*s, i| {
        s.* = try io.concurrent(df.Target(u32).sendTimeout, .{ &a.input, io, @as(u32, @intCast(i)), limit });
        started += 1;
    }
    a.node.complete();
    gate.release.set(io);
    for (&sends) |*s| try t.expectError(error.Closed, s.await(io));
    try a.node.completion.waitTimeout(io, limit);
    try t.expectEqual(1, gate.calls.load(.acquire));
}
