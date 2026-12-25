const std = @import("std");
const df = @import("zigui_dataflow");
const t = std.testing;
const io = t.io;
const limit: std.Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } };
const instant: std.Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(0) } };
const Action = df.ActionBlock(u32);

const Gate = struct {
    first: std.Io.Event = .unset,
    second: std.Io.Event = .unset,
    release: std.Io.Event = .unset,
    parent: std.Thread.Id,
    total: std.atomic.Value(usize) = .init(0),

    fn hold(ctx: *anyopaque, token: *const df.Token, value: u32) anyerror!void {
        const self: *Gate = @ptrCast(@alignCast(ctx));
        if (self.parent == std.Thread.getCurrentId()) return error.Inline;
        if (value == 1) self.first.set(io) else self.second.set(io);
        try self.release.waitTimeout(io, limit);
        try token.check();
        _ = self.total.fetchAdd(value, .monotonic);
    }
    fn transform(ctx: *anyopaque, _: *const df.Token, v: u32) anyerror!u32 {
        const self: *Gate = @ptrCast(@alignCast(ctx));
        if (v == 1) {
            self.first.set(io);
            try self.release.waitTimeout(io, limit);
        } else self.second.set(io);
        return 10 * v;
    }
};

test "execution capacity includes active callbacks; completion waits for both workers" {
    var gate: Gate = .{ .parent = std.Thread.getCurrentId() };
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    defer gate.release.set(io);
    const a = try Action.init(&g, .{ .capacity = 2, .max_concurrency = 2 }, Gate.hold, &gate);
    try a.input.post(1);
    try a.input.post(2);
    try gate.first.waitTimeout(io, limit);
    try gate.second.waitTimeout(io, limit);
    try t.expectError(error.Full, a.input.post(3));
    a.node.complete();
    try t.expectError(error.Timeout, a.node.completion.waitTimeout(io, instant));
    gate.release.set(io);
    try a.node.completion.waitTimeout(io, limit);
    try t.expectEqual(3, gate.total.load(.acquire));
    try t.expectEqual(2, a.node.metrics().peak_running);
    try t.expectEqual(0, a.node.metrics().running);
}

test "cancel signals the running delegate, discards queued items and keeps completion distinct" {
    var gate: Gate = .{ .parent = std.Thread.getCurrentId() };
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    defer gate.release.set(io);
    const a = try Action.init(&g, .{ .capacity = 2 }, Gate.hold, &gate);
    try a.input.post(1);
    try a.input.post(2);
    try gate.first.waitTimeout(io, limit);
    a.node.complete();
    a.node.cancel();
    try t.expectError(error.Timeout, a.node.completion.waitTimeout(io, instant));
    gate.release.set(io);
    try t.expectError(error.Canceled, a.node.completion.waitTimeout(io, limit));
    try t.expect(!gate.second.isSet());
    try t.expectEqual(0, gate.total.load(.acquire));
    try t.expectEqual(1, a.node.metrics().dropped);
}

test "parallel transformation obeys ordered and completion-order modes" {
    for ([_]bool{ true, false }) |ordered| {
        var gate: Gate = .{ .parent = std.Thread.getCurrentId() };
        var g = df.Graph.init(t.allocator, io);
        defer g.deinit();
        defer gate.release.set(io);
        const b = try df.TransformBlock(u32, u32).init(&g, .{
            .capacity = 2,
            .max_concurrency = 2,
            .ensure_ordered = ordered,
        }, Gate.transform, &gate);
        try b.input.post(1);
        try gate.first.waitTimeout(io, limit);
        try b.input.post(2);
        try gate.second.waitTimeout(io, limit);
        try t.expectError(error.Full, b.input.post(3));
        if (ordered) {
            try t.expect(b.output.tryReceive() == null);
        } else {
            try t.expectEqual(20, try b.output.receive(io));
        }
        gate.release.set(io);
        b.input.complete();
        try t.expectEqual(10, try b.output.receive(io));
        if (ordered) try t.expectEqual(20, try b.output.receive(io));
        try b.node.completion.waitTimeout(io, limit);
    }
}

test "fault does not release context while peer callback is still active" {
    const State = struct {
        gate: Gate = .{ .parent = 0 },
        fn fail(ctx: *anyopaque, token: *const df.Token, v: u32) anyerror!u32 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (v == 1) {
                self.gate.first.set(io);
                try self.gate.release.waitTimeout(io, limit);
                token.check() catch return error.PeerStopped;
                return v;
            }
            return error.BadSample;
        }
    };
    var state: State = .{};
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    defer state.gate.release.set(io);
    const b = try df.TransformBlock(u32, u32).init(&g, .{
        .max_concurrency = 2,
        .capacity = 2,
    }, State.fail, &state);
    const sink = try df.BufferBlock(u32).init(&g, .{});
    _ = try b.output.linkTo(&sink.input, .{ .propagate_completion = true });
    try b.input.post(1);
    try state.gate.first.waitTimeout(io, limit);
    try b.input.post(2);
    try t.expectError(error.Closed, b.input.sendTimeout(io, 3, limit));
    try t.expect(!b.node.completion.finished());
    state.gate.release.set(io);
    try t.expectError(error.Faulted, b.node.completion.waitTimeout(io, limit));
    try t.expectError(error.Faulted, sink.node.completion.waitTimeout(io, limit));
    try t.expectEqual(error.BadSample, sink.node.completion.cause().?);
    try t.expectEqual(2, b.node.completion.errors().len);
    try t.expectEqual(error.PeerStopped, b.node.completion.errors()[1]);
    try t.expectEqual(2, b.node.metrics().errors);
}

test "streaming expansion blocks at capacity, preserves empty turns, and wakes on shutdown" {
    const State = struct {
        pending: std.Io.Event = .unset,
        finished: std.Io.Event = .unset,
        fn expand(
            ctx: *anyopaque,
            _: *const df.Token,
            v: u32,
            out: *df.Emitter(u32),
        ) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (v == 0) return;
            try out.emit(v);
            try out.emit(v + 1);
            self.pending.set(io);
            try out.emit(v + 2);
            self.finished.set(io);
        }
    };
    var state: State = .{};
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const Many = df.TransformManyBlock(u32, u32);
    const opts = df.Options{ .capacity = 2, .max_concurrency = 2 };
    const b = try Many.init(&g, opts, State.expand, &state);
    try b.input.post(0);
    try b.input.post(20);
    try state.pending.waitTimeout(io, limit);
    try t.expect(!state.finished.isSet());
    b.node.complete();
    for (20..23) |v| try t.expectEqual(v, try b.output.receive(io));
    try b.node.completion.waitTimeout(io, limit);
    state.pending.reset();
    state.finished.reset();
    const other = try Many.init(&g, opts, State.expand, &state);
    try other.input.post(1);
    try state.pending.waitTimeout(io, limit);
    g.cancel();
    try t.expectError(error.Canceled, other.node.completion.waitTimeout(io, limit));
    try t.expect(!state.finished.isSet());
    try t.expect(other.output.tryReceive() == null);
}

test "scheduler start failure joins partial workers; graph stays usable and reports events" {
    const State = struct {
        starts: usize = 0,
        trace: [8]df.Trace.Event = undefined,
        len: usize = 0,
        fn spawn(
            ctx: *anyopaque,
            run: *const fn (*anyopaque) void,
            arg: *anyopaque,
        ) df.InitError!std.Thread {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.starts += 1;
            if (self.starts == 2) return error.ConcurrencyUnavailable;
            return std.Thread.spawn(.{}, struct {
                fn start(f: *const fn (*anyopaque) void, p: *anyopaque) void {
                    f(p);
                }
            }.start, .{ run, arg });
        }
        fn record(ctx: *anyopaque, _: usize, event: df.Trace.Event) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.trace[self.len] = event;
            self.len += 1;
        }
    };
    var state: State = .{};
    var gate: Gate = .{ .parent = std.Thread.getCurrentId() };
    gate.release.set(io);
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    g.trace = .{ .context = &state, .record = State.record };
    const scheduler = df.Scheduler{ .context = &state, .spawn = State.spawn };
    try t.expectError(error.InvalidOptions, Action.init(&g, .{ .capacity = 0 }, Gate.hold, &gate));
    try t.expectError(error.InvalidOptions, Action.init(&g, .{
        .max_concurrency = 0,
    }, Gate.hold, &gate));
    try t.expectError(error.ConcurrencyUnavailable, Action.init(&g, .{
        .scheduler = scheduler,
        .max_concurrency = 2,
    }, Gate.hold, &gate));
    const a = try Action.init(&g, .{ .scheduler = scheduler }, Gate.hold, &gate);
    try a.input.post(1);
    a.input.complete();
    try a.node.completion.waitTimeout(io, limit);
    try t.expectEqualSlices(df.Trace.Event, &.{
        .created, .accepted, .started, .returned, .completed,
    }, state.trace[0..state.len]);
    try t.expectEqual(3, state.starts);
}
