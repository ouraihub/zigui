//! Ordering theories in source-row order, including threading-only cases.
const std = @import("std");
const df = @import("zigui_dataflow");
const h = @import("harness.zig");
const t = std.testing;
const io = t.io;
const unbounded = -1;

fn ordered(mode: h.Mode, mmpt: isize, dop: isize, ensure: ?bool) !void {
    const iters = 32;
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    var options = df.Options{
        .capacity = iters,
        .max_messages_per_task = if (mmpt == unbounded) null else @intCast(mmpt),
        .max_concurrency = if (dop == unbounded) 4 else @intCast(dop),
    };
    if (ensure) |value| options.ensure_ordered = value else try t.expect(options.ensure_ordered);
    const b = try h.block(mode, &g, options);
    try postRange(b, 0, iters);
    for (0..iters) |i| try t.expectEqual(i, try h.receive(&b.output));
    b.node.complete();
    try h.done(b);
    if (mmpt != unbounded) try t.expect(b.node.metrics().worker_yields > 0);
}

fn postRange(b: *h.Many, start: usize, end: usize) !void {
    for (start..end) |i| try b.input.post(i);
}

test "TransformManyBlockTests.TestOrdering_Sync_OrderedEnabled#1" {
    try ordered(.direct, unbounded, 1, null);
}

test "TransformManyBlockTests.TestOrdering_Sync_OrderedEnabled#2" {
    try ordered(.direct, unbounded, 2, null);
}

// DIFF: four workers replace unbounded parallelism.
test "TransformManyBlockTests.TestOrdering_Sync_OrderedEnabled#3" {
    try ordered(.direct, unbounded, unbounded, null);
}

test "TransformManyBlockTests.TestOrdering_Sync_OrderedEnabled#4" {
    try ordered(.direct, 1, 1, null);
}

test "TransformManyBlockTests.TestOrdering_Sync_OrderedEnabled#5" {
    try ordered(.direct, 1, 2, null);
}

// DIFF: four workers replace unbounded parallelism.
test "TransformManyBlockTests.TestOrdering_Sync_OrderedEnabled#6" {
    try ordered(.direct, 1, unbounded, null);
}

test "TransformManyBlockTests.TestOrdering_Sync_OrderedEnabled#7" {
    try ordered(.direct, 2, 2, true);
}

test "TransformManyBlockTests.TestOrdering_Sync_OrderedEnabled#8" {
    try ordered(.direct, 2, 1, false);
}

test "TransformManyBlockTests.TestOrdering_Async_OrderedEnabled#1" {
    try ordered(.task, unbounded, 1, null);
}

test "TransformManyBlockTests.TestOrdering_Async_OrderedEnabled#2" {
    try ordered(.task, unbounded, 2, null);
}

// DIFF: four workers replace unbounded parallelism.
test "TransformManyBlockTests.TestOrdering_Async_OrderedEnabled#3" {
    try ordered(.task, unbounded, unbounded, null);
}

test "TransformManyBlockTests.TestOrdering_Async_OrderedEnabled#4" {
    try ordered(.task, 1, 1, null);
}

test "TransformManyBlockTests.TestOrdering_Async_OrderedEnabled#5" {
    try ordered(.task, 1, 2, null);
}

// DIFF: four workers replace unbounded parallelism.
test "TransformManyBlockTests.TestOrdering_Async_OrderedEnabled#6" {
    try ordered(.task, 1, unbounded, null);
}

test "TransformManyBlockTests.TestOrdering_Async_OrderedEnabled#7" {
    try ordered(.task, 2, 2, true);
}

test "TransformManyBlockTests.TestOrdering_Async_OrderedEnabled#8" {
    try ordered(.task, 2, 1, false);
}

test "TransformManyBlockTests.TestOrdering_Sync_OrderedEnabledAsyncEnumerable#1" {
    try ordered(.stream, unbounded, 1, null);
}

test "TransformManyBlockTests.TestOrdering_Sync_OrderedEnabledAsyncEnumerable#2" {
    try ordered(.stream, unbounded, 2, null);
}

// DIFF: four workers replace unbounded parallelism.
test "TransformManyBlockTests.TestOrdering_Sync_OrderedEnabledAsyncEnumerable#3" {
    try ordered(.stream, unbounded, unbounded, null);
}

test "TransformManyBlockTests.TestOrdering_Sync_OrderedEnabledAsyncEnumerable#4" {
    try ordered(.stream, 1, 1, null);
}

test "TransformManyBlockTests.TestOrdering_Sync_OrderedEnabledAsyncEnumerable#5" {
    try ordered(.stream, 1, 2, null);
}

// DIFF: four workers replace unbounded parallelism.
test "TransformManyBlockTests.TestOrdering_Sync_OrderedEnabledAsyncEnumerable#6" {
    try ordered(.stream, 1, unbounded, null);
}

test "TransformManyBlockTests.TestOrdering_Sync_OrderedEnabledAsyncEnumerable#7" {
    try ordered(.stream, 2, 2, true);
}

test "TransformManyBlockTests.TestOrdering_Sync_OrderedEnabledAsyncEnumerable#8" {
    try ordered(.stream, 2, 1, false);
}

const Reverse = struct {
    trusted: bool,
    gates: [10]h.Gate = @splat(.{}),

    fn emit(raw: *anyopaque, v: usize, seq: h.Sequence) !void {
        const self: *Reverse = @ptrCast(@alignCast(raw));
        try self.gates[v].pause();
        if (self.trusted) {
            for ([_]usize{v}) |item| try seq.emit(item);
        } else try seq.emit(v);
    }
};

fn disabled(mode: h.Mode, trusted: bool) !void {
    var state: Reverse = .{ .trusted = trusted };
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    defer for (&state.gates) |*gate| gate.release.set(io);
    const n: usize = if (mode == .task) 10 else 2;
    const options = df.Options{ .max_concurrency = n, .ensure_ordered = false };
    const b = try h.create(mode, &g, options, Reverse.emit, &state);
    try postRange(b, 0, n);
    for (state.gates[0..n]) |*gate| try gate.entered.waitTimeout(io, h.limit);
    for (0..n) |i| {
        const value = n - 1 - i;
        state.gates[value].release.set(io);
        try t.expectEqual(value, try h.receive(&b.output));
    }
    b.node.complete();
    try h.done(b);
}

// DIFF: Ten workers await ten futures; the emitter has no trusted-array fast path.
test "TransformManyBlockTests.TestOrdering_Async_OrderedDisabled#1" {
    try disabled(.task, true);
}

// DIFF: Ten workers await ten futures; the emitter streams values without an iterator.
test "TransformManyBlockTests.TestOrdering_Async_OrderedDisabled#2" {
    try disabled(.task, false);
}

// DIFF: Array elements pass through the same emitter as generated results.
test "TransformManyBlockTests.TestOrdering_Sync_OrderedDisabled#1" {
    try disabled(.direct, true);
}

// DIFF: A direct yield replaces Enumerable.Repeat.
test "TransformManyBlockTests.TestOrdering_Sync_OrderedDisabled#2" {
    try disabled(.direct, false);
}

// DIFF: Array elements use per-yield futures, not trusted async iteration.
test "TransformManyBlockTests.TestOrdering_Sync_OrderedDisabledAsyncEnumerable#1" {
    try disabled(.stream, true);
}

// DIFF: An individual Io yield replaces AsyncEnumerable.Repeat.
test "TransformManyBlockTests.TestOrdering_Sync_OrderedDisabledAsyncEnumerable#2" {
    try disabled(.stream, false);
}

fn rendezvous(raw: *anyopaque, i: usize, seq: h.Sequence) !void {
    const events: *[2]std.Io.Event = @ptrCast(@alignCast(raw));
    events[i].set(io);
    try events[1 - i].waitTimeout(io, h.limit);
    try seq.emit(42);
}

fn blocking(mode: h.Mode, ensure: bool) !void {
    var events: [2]std.Io.Event = @splat(.unset);
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const options = df.Options{ .max_concurrency = 2, .ensure_ordered = ensure };
    const b = try h.create(mode, &g, options, rendezvous, &events);
    try postRange(b, 0, 2);
    for (0..2) |_| try t.expectEqual(42, try h.receive(&b.output));
    b.node.complete();
    try h.done(b);
}

test "TransformManyBlockTests.TestOrdering_Sync_BlockingEnumeration_NoDeadlock#1" {
    try blocking(.direct, false);
}

test "TransformManyBlockTests.TestOrdering_Sync_BlockingEnumeration_NoDeadlock#2" {
    try blocking(.direct, true);
}

// DIFF: Both callbacks rendezvous before issuing their Io-backed yields.
test "TransformManyBlockTests.TestOrdering_Sync_BlockingEnumeration_NoDeadlockAsyncEnumerable#1" {
    try blocking(.stream, false);
}

// DIFF: Both callbacks rendezvous before issuing their Io-backed yields.
test "TransformManyBlockTests.TestOrdering_Sync_BlockingEnumeration_NoDeadlockAsyncEnumerable#2" {
    try blocking(.stream, true);
}
