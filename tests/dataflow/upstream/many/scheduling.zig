//! Scheduler boundary and concurrent admission/drain matrices.
const std = @import("std");
const df = @import("zigui_dataflow");
const h = @import("harness.zig");
const t = std.testing;
const io = t.io;

threadlocal var on_scheduler = false;

fn launch(run: *const fn (*anyopaque) void, arg: *anyopaque) void {
    on_scheduler = true;
    defer on_scheduler = false;
    run(arg);
}

fn spawn(
    _: *anyopaque,
    run: *const fn (*anyopaque) void,
    arg: *anyopaque,
) df.InitError!std.Thread {
    return std.Thread.spawn(.{}, launch, .{ run, arg });
}

const Scheduled = struct {
    fn start(
        _: *anyopaque,
        _: *const df.Token,
        v: usize,
        out: *df.Emitter(usize),
    ) std.Io.ConcurrentError!h.Many.Future {
        return io.concurrent(next, .{ on_scheduler, v, out });
    }

    fn next(started_here: bool, value: usize, out: *df.Emitter(usize)) anyerror!void {
        try t.expect(started_here);
        try t.expect(!on_scheduler);
        var emit = try io.concurrent(df.Emitter(usize).emit, .{ out, value });
        try emit.await(io);
        try t.expect(!on_scheduler);
    }
};

// DIFF: The scheduler owns the worker, not the Io task or its continuation after a yield.
test "TransformManyBlockTests.TestScheduling_MoveNextAsync_RunsOnTargetScheduler" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    try t.expect(!on_scheduler);
    const opts = df.Options{ .scheduler = .{ .context = &g, .spawn = spawn } };
    const b = try h.Many.initAsync(&g, opts, Scheduled.start, &g);
    for (0..2) |i| try b.input.post(i);
    b.node.complete();
    for (0..2) |i| try t.expectEqual(i, try h.receive(&b.output));
    try h.done(b);
}

const messages = 8;

fn repeat(raw: *anyopaque, v: usize, seq: h.Sequence) !void {
    const repeats: *const usize = @ptrCast(@alignCast(raw));
    for (0..repeats.*) |_| try seq.emit(v);
}

fn consume(b: *h.Many, repeats: usize, ordered: bool) !void {
    var counts: [messages]usize = @splat(0);
    var n: usize = 0;
    while (b.output.receive(io)) |v| {
        try t.expect(v < messages);
        if (ordered) try t.expectEqual(n / repeats, v);
        counts[v] += 1;
        n += 1;
    } else |err| if (err != error.Closed) return err;
    for (counts) |count| try t.expectEqual(repeats, count);
}

fn producerConsumer(mode: h.Mode, dop: usize, elements: usize, ordered: bool) !void {
    for ([_]usize{ messages, 1, 2 }) |capacity| {
        for (h.both) |custom| {
            var repeats = elements;
            var g = df.Graph.init(t.allocator, io);
            defer g.deinit();
            const b = try h.create(mode, &g, .{
                .capacity = capacity,
                .max_concurrency = dop,
                .ensure_ordered = ordered,
                .scheduler = if (custom) .{ .context = &g, .spawn = spawn } else null,
            }, repeat, &repeats);
            var reader = try io.concurrent(consume, .{ b, repeats, ordered });
            defer reader.cancel(io) catch {};
            for (0..messages) |i| try b.input.sendTimeout(io, i, h.limit);
            b.node.complete();
            try h.done(b);
            try reader.await(io);
        }
    }
}

test "TransformManyBlockTests.TestProducerConsumer" {
    for (h.delegates) |mode| {
        for ([_]usize{ 1, 2 }) |dop| {
            for ([_]usize{ 1, 3, 5 }) |n| try producerConsumer(mode, dop, n, true);
        }
    }
}

test "TransformManyBlockTests.TestProducerConsumerAsyncEnumerable" {
    for (h.both) |ordered| {
        for ([_]usize{ 1, 2, 8 }) |dop| {
            for ([_]usize{ 1, 5, 100 }) |n| try producerConsumer(.stream, dop, n, ordered);
        }
    }
}
