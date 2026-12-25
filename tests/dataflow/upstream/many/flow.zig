//! Linked flows, counting and backpressure for both TransformMany fixtures.
const std = @import("std");
const df = @import("zigui_dataflow");
const h = @import("harness.zig");
const t = std.testing;
const io = t.io;
const Buffer = df.BufferBlock(usize);

fn double(_: *anyopaque, value: usize, seq: h.Sequence) !void {
    try seq.emit(2 * value);
}

fn receives(mode: h.Mode) !void {
    for (0..2) |_| {
        var g = df.Graph.init(t.allocator, io);
        defer g.deinit();
        const b = try h.create(mode, &g, .{}, double, &g);
        for (0..5) |i| try b.input.post(i);
        for (0..5) |i| try t.expectEqual(i * 2, try h.receive(&b.output));
        try t.expect(b.output.tryReceive() == null);
        b.node.complete();
        try h.done(b);
    }
}

test "TransformManyBlockTests.TestReceives" {
    for (h.delegates) |mode| try receives(mode);
}

test "TransformManyBlockTests.TestReceivesAsyncEnumerable" {
    try receives(.stream);
}

fn increment(_: *anyopaque, value: usize, seq: h.Sequence) !void {
    try seq.emit(value + 1);
}

fn circular(mode: h.Mode) !void {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try h.create(mode, &g, .{}, increment, &g);
    _ = try b.output.linkTo(&b.input, .{ .max_messages = 31 });
    try b.input.post(0);
    try t.expectEqual(32, try h.receive(&b.output));
    b.node.complete();
    try h.done(b);
}

// DIFF: the closing edge declares a finite budget.
test "TransformManyBlockTests.TestCircularLinking" {
    for (h.delegates) |mode| try circular(mode);
}

// DIFF: the closing edge declares a finite budget.
test "TransformManyBlockTests.TestCircularLinkingAsyncEnumerable" {
    try circular(.stream);
}

fn chain(mode: h.Mode, batch: bool) !void {
    for (h.both) |post| {
        var g = df.Graph.init(t.allocator, io);
        defer g.deinit();
        const first = try h.create(mode, &g, .{}, double, &g);
        var tail = first;
        for (1..4) |_| {
            const next = try h.create(mode, &g, .{}, double, &g);
            _ = try tail.output.linkTo(&next.input, .{ .propagate_completion = true });
            tail = next;
        }
        for (0..10) |i| {
            if (post) try first.input.post(i) else try first.input.sendTimeout(io, i, h.limit);
            if (!batch) try t.expectEqual(16 * i, try h.receive(&tail.output));
        }
        first.node.complete();
        if (batch) {
            for (0..10) |i| try t.expectEqual(16 * i, try h.receive(&tail.output));
        }
        try h.done(tail);
    }
}

test "TransformManyBlockTests.TestChainedSendReceive" {
    for (h.delegates) |mode| try chain(mode, false);
}

// DIFF: Each stage awaits an Io future per yield.
test "TransformManyBlockTests.TestChainedSendReceiveAsyncEnumerable" {
    try chain(.stream, false);
}

// DIFF: Ordered sendTimeout calls wait for admission rather than building a Task array.
test "TransformManyBlockTests.TestSendAllThenReceive" {
    for (h.delegates) |mode| try chain(mode, true);
}

// DIFF: Ordered sends feed four stages of Io-backed yields.
test "TransformManyBlockTests.TestSendAllThenReceiveAsyncEnumerable" {
    try chain(.stream, true);
}

fn signal(raw: *anyopaque, value: usize, seq: h.Sequence) !void {
    const ready: *std.Io.Event = @ptrCast(@alignCast(raw));
    try seq.emit(value);
    ready.set(io);
}

fn reserve(mode: h.Mode) !void {
    for (1..3) |i| {
        var ready: std.Io.Event = .unset;
        var g = df.Graph.init(t.allocator, io);
        defer g.deinit();
        const b = try h.create(mode, &g, .{}, signal, &ready);
        try b.input.post(i);
        try ready.waitTimeout(io, h.limit);
        const r = b.output.reserve() orelse return error.NotReserved;
        try t.expectEqual(i, r.value);
        try t.expect(b.output.reserve() == null);
        try t.expect(b.output.tryReceive() == null);
        if (i == 1) {
            r.release();
            try t.expectEqual(i, b.output.tryReceive());
        } else try t.expectEqual(i, try r.consume());
        try t.expectError(error.InvalidReservation, r.consume());
        try t.expect(b.output.tryReceive() == null);
        b.node.complete();
        try h.done(b);
    }
}

// DIFF: Unique reservation handles replace target-specific headers and postponed mocks.
test "TransformManyBlockTests.TestReserveReleaseConsume" {
    try reserve(.direct);
}

// DIFF: Reserve the async yield by handle, not target and message header.
test "TransformManyBlockTests.TestReserveReleaseConsumeAsyncEnumerable" {
    try reserve(.stream);
}

fn gated(raw: *anyopaque, v: usize, seq: h.Sequence) !void {
    const gates: [*]h.Gate = @ptrCast(@alignCast(raw));
    try gates[v].pause();
    try seq.emit(v);
}

fn inputCount(mode: h.Mode) !void {
    var gates: [4]h.Gate = @splat(.{});
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    defer for (&gates) |*gate| gate.release.set(io);
    const b = try h.create(mode, &g, .{}, gated, &gates);
    for ([_]usize{ 0, 2 }) |base| {
        try b.input.post(base);
        try b.input.post(base + 1);
        for (base..base + 2) |v| {
            try gates[v].entered.waitTimeout(io, h.limit);
            try t.expectEqual(base + 1 - v, b.node.metrics().queued);
            gates[v].release.set(io);
        }
    }
    b.node.complete();
    for (0..4) |i| try t.expectEqual(i, try h.receive(&b.output));
    try h.done(b);
}

test "TransformManyBlockTests.TestInputCount" {
    for (h.delegates) |mode| try inputCount(mode);
}

// DIFF: Gate the callback before starting each asynchronous yield.
test "TransformManyBlockTests.TestInputCountAsyncEnumerable" {
    try inputCount(.stream);
}

fn count(mode: h.Mode) !void {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try h.block(mode, &g, .{});
    try h.expectEmpty(b);
    const outputs = try Buffer.init(&g, .{});
    _ = try b.output.linkTo(&outputs.input, .{});
    for (1..11) |i| try b.input.post(i);
    b.node.complete();
    try h.done(b);
    try t.expectEqual(10, outputs.node.metrics().queued);
    for (1..11) |i| {
        try t.expectEqual(i, outputs.output.tryReceive());
        try t.expectEqual(10 - i, outputs.node.metrics().queued);
    }
}

test "TransformManyBlockTests.TestCount" {
    try count(.direct);
}

test "TransformManyBlockTests.TestCountAsyncEnumerable" {
    try count(.stream);
}

fn excess(b: *h.Many, v: usize, entered: *std.Io.Event) anyerror!void {
    entered.set(io);
    try t.expectError(error.Closed, b.input.sendTimeout(io, v, h.limit));
}

fn postponed(mode: h.Mode) !void {
    for ([_]usize{ 1, 3 }) |capacity| {
        var gates: [3]h.Gate = @splat(.{});
        var g = df.Graph.init(t.allocator, io);
        defer g.deinit();
        defer for (&gates) |*gate| gate.release.set(io);
        const b = try h.create(mode, &g, .{ .capacity = capacity }, gated, &gates);
        for (0..capacity) |i| try b.input.sendTimeout(io, i, h.limit);
        try gates[0].entered.waitTimeout(io, h.limit);
        try t.expectError(error.Full, b.input.post(capacity));
        var started: [10]std.Io.Event = @splat(.unset);
        var pending: [10]std.Io.Future(anyerror!void) = undefined;
        var n: usize = 0;
        defer for (pending[0..n]) |*task| task.cancel(io) catch {};
        for (&started, 0..) |*event, i| {
            pending[i] = try io.concurrent(excess, .{ b, capacity + i, event });
            n += 1;
            try event.waitTimeout(io, h.limit);
        }
        b.node.complete();
        for (&pending) |*task| try task.await(io);
        for (&gates) |*gate| gate.release.set(io);
        for (0..capacity) |i| try t.expectEqual(i, try h.receive(&b.output));
        try h.done(b);
        try t.expectEqual(capacity, b.node.metrics().accepted);

        const other = try h.block(mode, &g, .{ .capacity = capacity });
        for (0..capacity) |i| try other.input.sendTimeout(io, i, h.limit);
        try t.expect(try other.output.outputAvailable(io, h.limit));
        try t.expect(other.output.count() > 0);
        try t.expectError(error.Full, other.input.post(capacity));
        try t.expectEqual(0, try h.receive(&other.output));
        try other.input.sendTimeout(io, capacity, h.limit);
        other.node.complete();
        for (1..capacity + 1) |i| try t.expectEqual(i, try h.receive(&other.output));
        try h.done(other);
    }
}

test "TransformManyBlockTests.TestMessagePostponement" {
    for (h.delegates) |mode| try postponed(mode);
}

test "TransformManyBlockTests.TestMessagePostponementAsyncEnumerable" {
    try postponed(.stream);
}
