//! Yield boundaries, failures, zero-output turns and reuse of backing state.
const std = @import("std");
const df = @import("zigui_dataflow");
const h = @import("harness.zig");
const t = std.testing;
const io = t.io;

fn range(raw: *anyopaque, _: usize, seq: h.Sequence) !void {
    const steps: *[10]h.Gate = @ptrCast(@alignCast(raw));
    for (steps, 0..) |*gate, i| {
        if (seq.stream) try gate.pause();
        try seq.emit(i);
    }
}

fn yields(mode: h.Mode) !void {
    var steps: [10]h.Gate = @splat(.{});
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    defer for (&steps) |*gate| gate.release.set(io);
    const b = try h.create(mode, &g, .{}, range, &steps);
    try b.input.post(42);
    b.node.complete();
    for (&steps, 0..) |*gate, i| {
        if (mode == .stream) {
            try gate.entered.waitTimeout(io, h.limit);
            try t.expect(b.output.tryReceive() == null);
            gate.release.set(io);
        }
        try t.expect(!b.node.completion.finished());
        try t.expectEqual(i, try h.receive(&b.output));
    }
    try h.done(b);
}

test "TransformManyBlockTests.TestMultipleYields" {
    try yields(.direct);
}

// DIFF: Synchronize and release individual Io-backed yields instead of MoveNextAsync.
test "TransformManyBlockTests.TestMultipleYieldsAsyncEnumerable" {
    try yields(.stream);
}

const Failure = struct {
    cause: anyerror,
    gate: h.Gate = .{},
    emitted: usize = 0,

    fn fail(raw: *anyopaque, _: usize, seq: h.Sequence) !void {
        const self: *Failure = @ptrCast(@alignCast(raw));
        try self.gate.pause();
        if (self.cause == error.Format) {
            for (0..3) |i| {
                try seq.emit(i);
                self.emitted += 1;
            }
        }
        return self.cause;
    }
};

fn exceptions(mode: h.Mode, cause: anyerror) !void {
    var state: Failure = .{ .cause = cause };
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    defer state.gate.release.set(io);
    const b = try h.create(mode, &g, .{}, Failure.fail, &state);
    for (0..3) |i| try b.input.post(i);
    state.gate.release.set(io);
    try t.expectError(error.Faulted, h.done(b));
    try t.expectEqual(cause, b.node.completion.cause().?);
    try h.expectEmpty(b);
    try t.expectEqual(@as(usize, if (cause == error.Format) 3 else 0), state.emitted);
}

// DIFF: A task factory can only fail with ConcurrencyUnavailable; task bodies carry other errors.
test "TransformManyBlockTests.TestExceptions" {
    try exceptions(.direct, error.InvalidCast);
    try exceptions(.task, error.InvalidTimeZone);
    for (h.delegates) |mode| try exceptions(mode, error.Format);
    const Factory = struct {
        fn start(
            _: *anyopaque,
            _: *const df.Token,
            _: usize,
            _: *df.Emitter(usize),
        ) std.Io.ConcurrentError!h.Many.Future {
            return error.ConcurrencyUnavailable;
        }
    };
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try h.Many.initAsync(&g, .{}, Factory.start, &g);
    try b.input.post(1);
    try t.expectError(error.Faulted, h.done(b));
    try t.expectEqual(error.ConcurrencyUnavailable, b.node.completion.cause().?);
    try h.expectEmpty(b);
}

// DIFF: Async iteration uses a future per yield; Zig errors replace CLR exceptions.
test "TransformManyBlockTests.TestExceptionsAsyncEnumerable" {
    try exceptions(.stream, error.InvalidCast);
    try exceptions(.stream, error.Format);
}

fn cancelEven(raw: *anyopaque, value: usize, seq: h.Sequence) !void {
    const gate: *h.Gate = @ptrCast(@alignCast(raw));
    if (value % 2 == 0) {
        try gate.pause();
        return error.Canceled;
    }
    try seq.emit(value);
}

fn cancellation(mode: h.Mode) !void {
    var gate: h.Gate = .{};
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    defer gate.release.set(io);
    const b = try h.create(mode, &g, .{}, cancelEven, &gate);
    try b.input.post(0);
    try b.input.post(1);
    b.node.complete();
    gate.release.set(io);
    try t.expectEqual(1, try h.receive(&b.output));
    try h.done(b);
    try t.expectEqual(0, b.node.metrics().errors);
    try h.expectEmpty(b);
}

test "TransformManyBlockTests.TestCancellationExceptionsIgnored" {
    for (h.delegates) |mode| try cancellation(mode);
}

test "TransformManyBlockTests.TestCancellationExceptionsIgnoredAsyncEnumerable" {
    try cancellation(.stream);
}

fn oddOnly(_: *anyopaque, v: usize, seq: h.Sequence) !void {
    if (v % 2 != 0) try seq.emit(v);
}

// DIFF: Futures are non-null; a completed task with no emits represents the skipped item.
test "TransformManyBlockTests.TestNullTasksIgnored" {
    for ([_]usize{ 4, 1, 2 }) |dop| {
        var g = df.Graph.init(t.allocator, io);
        defer g.deinit();
        const opts = df.Options{ .capacity = 32, .max_concurrency = dop };
        const b = try h.create(.task, &g, opts, oddOnly, &g);
        for (0..32) |i| try b.input.post(i);
        b.node.complete();
        for (0..16) |i| try t.expectEqual(2 * i + 1, try h.receive(&b.output));
        try h.done(b);
    }
}

fn variable(_: *anyopaque, v: usize, seq: h.Sequence) !void {
    if (v % 3 == 1) return;
    try seq.emit(v);
    if (v % 3 == 2) try seq.emit(v + 1);
}

fn emptyTurns(mode: h.Mode) !void {
    const messages = 30;
    for ([_]usize{ 1, 4 }) |dop| {
        for ([_]usize{ messages, 1, 2 }) |capacity| {
            var g = df.Graph.init(t.allocator, io);
            defer g.deinit();
            const opts = df.Options{ .capacity = capacity, .max_concurrency = dop };
            const b = try h.create(mode, &g, opts, variable, &g);
            const source = try df.BufferBlock(usize).init(&g, .{ .capacity = messages });
            for (0..messages) |i| try source.input.post(i);
            source.node.complete();
            _ = try source.output.linkTo(&b.input, .{ .propagate_completion = true });
            for (0..messages / 3) |i| {
                for ([_]usize{ 0, 2, 3 }) |offset| {
                    try t.expectEqual(3 * i + offset, try h.receive(&b.output));
                }
            }
            try h.done(b);
            try t.expectEqual(messages, b.node.metrics().delivered);
        }
    }
}

// DIFF: Bound the large case to four workers and enough credits for the full input.
test "TransformManyBlockTests.TestYieldingNoResults" {
    try emptyTurns(.direct);
}

// DIFF: Bounded parallelism, with a separate future for each non-empty yield.
test "TransformManyBlockTests.TestYieldingNoResultsAsyncEnumerable" {
    try emptyTurns(.stream);
}

const Reuse = struct {
    single: bool,
    slot: [1]usize = undefined,
    block: *h.Many = undefined,

    fn next(raw: *anyopaque, v: usize, seq: h.Sequence) !void {
        const self: *Reuse = @ptrCast(@alignCast(raw));
        if (v == 32) return self.block.node.complete();
        var local: [1]usize = undefined;
        const list = if (self.single) &self.slot else &local;
        list[0] = v + 1;
        for (list) |item| try seq.emit(item);
        list[0] = 0;
    }
};

fn reuse(mode: h.Mode) !void {
    for ([_]usize{ 16, 2 }) |capacity| {
        for ([_]usize{ 1, 4 }) |dop| {
            var state: Reuse = .{ .single = dop == 1 };
            var g = df.Graph.init(t.allocator, io);
            defer g.deinit();
            const opts = df.Options{ .capacity = capacity, .max_concurrency = dop };
            const b = try h.create(mode, &g, opts, Reuse.next, &state);
            state.block = b;
            const verifier = try df.BufferBlock(usize).init(&g, .{});
            _ = try b.output.linkTo(&verifier.input, .{});
            _ = try verifier.output.linkTo(&b.input, .{ .max_messages = 32 });
            try b.input.sendTimeout(io, 0, h.limit);
            try h.done(b);
            try t.expectEqual(32, b.node.metrics().delivered);
        }
    }
}

// DIFF: Emit copies each value from the reused array.
test "TransformManyBlockTests.TestArrayListReusePossibleForDop1" {
    for (h.delegates) |mode| try reuse(mode);
}

// DIFF: Await each value before reusing the slot.
test "TransformManyBlockTests.TestArrayListReusePossibleForDop1AsyncEnumerable" {
    try reuse(.stream);
}
