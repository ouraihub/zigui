const std = @import("std");
const df = @import("zigui_dataflow");
const t = std.testing;
const io = t.io;
const Source = df.Source(u32);
const Buffer = df.BufferBlock(u32);
const limit: std.Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } };

test "iterator stops after drain" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try Buffer.init(&g, .{});
    var stream = df.receiveAll(u32, &b.output);
    try b.input.post(7);
    try t.expectEqual(@as(?u32, 7), try stream.next(io));
    b.node.complete();
    try t.expectEqual(@as(?u32, null), try stream.next(io));
}

test "iterator honors a canceled stage" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try Buffer.init(&g, .{});
    var stream = df.receiveAll(u32, &b.output);
    var token = df.Token{ .graph = &g };
    token.requested.store(true, .release);
    try t.expectError(error.Canceled, stream.nextWithToken(&token, .none));
}

test "DataflowBlockExtensionTests.ReceiveAllAsync_NotIdempotent" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try df.BroadcastBlock(u32).init(&g, .{});
    var a = df.receiveAll(u32, &b.output);
    var other = df.receiveAll(u32, &b.output);
    try b.input.post(1);
    try t.expectEqual(1, (try a.next(io)).?);
    try t.expectEqual(1, (try other.next(io)).?);
    try b.input.post(2);
    b.node.complete();
    try t.expectEqual(2, (try a.next(io)).?);
    try t.expect(try a.next(io) == null);
    try t.expectEqual(2, (try other.next(io)).?);
}
test "DataflowBlockExtensionTests.ReceiveAllAsync_UseMoveNextAsyncAfterCompleted_ReturnsFalse" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try Buffer.init(&g, .{});
    var stream = df.receiveAll(u32, &b.output);
    var f = try io.concurrent(df.ReceiveAll(u32).next, .{ &stream, io });
    b.node.complete();
    try t.expect(try f.await(io) == null);
    try t.expect(try stream.next(io) == null);
}
test "DataflowBlockExtensionTests.ReceiveAllAsync_AvailableDataCompletesSynchronously" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try Buffer.init(&g, .{});
    for (100..110) |i| {
        try b.input.post(@intCast(i));
        try t.expectEqual(i, b.output.tryReceive().?);
    }
}
test "DataflowBlockExtensionTests.ReceiveAllAsync_UnavailableDataCompletesAsynchronously" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try Buffer.init(&g, .{});
    for (100..110) |i| {
        try t.expect(b.output.tryReceive() == null);
        var f = try io.concurrent(Source.receive, .{ &b.output, io });
        defer _ = f.cancel(io) catch null;
        try b.input.post(@intCast(i));
        try t.expectEqual(i, try f.await(io));
    }
}
fn produce(b: *Buffer, n: usize) !u32 {
    defer b.node.complete();
    var total: u32 = 0;
    for (0..n) |i| {
        const value: u32 = @intCast(i);
        try b.input.sendTimeout(io, value, limit);
        total += value;
    }
    return total;
}
fn consume(n: usize) !void {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try Buffer.init(&g, .{ .capacity = 4 });
    var f = try io.concurrent(produce, .{ b, n });
    defer _ = f.cancel(io) catch null;
    var total: u32 = 0;
    var count: usize = 0;
    var stream = df.receiveAll(u32, &b.output);
    while (try stream.nextTimeout(io, limit)) |v| {
        try t.expectEqual(count, v);
        count += 1;
        total += v;
    }
    try t.expectEqual(n, count);
    try t.expectEqual(try f.await(io), total);
}
test "DataflowBlockExtensionTests.ReceiveAllAsync_ProducerConsumer_ConsumesAllData#1" {
    try consume(0);
}
test "DataflowBlockExtensionTests.ReceiveAllAsync_ProducerConsumer_ConsumesAllData#2" {
    try consume(1);
}
test "DataflowBlockExtensionTests.ReceiveAllAsync_ProducerConsumer_ConsumesAllData#3" {
    try consume(128);
}

test "DataflowBlockExtensionTests.ReceiveAllAsync_MultipleEnumerationsToEnd" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try Buffer.init(&g, .{});
    try b.input.post(42);
    b.node.complete();
    try t.expectEqual(42, try b.output.receive(io));
    for (0..2) |_| {
        const source = &b.output;
        for (0..2) |_| try t.expectError(error.Closed, source.receive(io));
    }
}
fn single(same: bool, dispose: bool) !void {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try Buffer.init(&g, .{});
    const shared = &b.output;
    for (0..10) |i| {
        try b.input.post(@intCast(i));
        const source = if (same) shared else &b.output;
        if (dispose) {
            const held = source.reserve().?;
            try t.expectEqual(i, try held.consume());
            held.release();
        } else try t.expectEqual(i, source.tryReceive().?);
        try t.expect(shared.tryReceive() == null);
    }
}
// DIFF: reborrow a port rather than allocate an enumerator.
test "DataflowBlockExtensionTests.ReceiveAllAsync_MultipleSingleElementEnumerations_AllItemsEnumerated#1" {
    try single(false, false);
}
// DIFF: release the consumed reservation; no enumerator resource.
test "DataflowBlockExtensionTests.ReceiveAllAsync_MultipleSingleElementEnumerations_AllItemsEnumerated#2" {
    try single(false, true);
}
// DIFF: a shared port replaces the enumerable.
test "DataflowBlockExtensionTests.ReceiveAllAsync_MultipleSingleElementEnumerations_AllItemsEnumerated#3" {
    try single(true, false);
}
// DIFF: a shared port and release after consume replace enumerable disposal.
test "DataflowBlockExtensionTests.ReceiveAllAsync_MultipleSingleElementEnumerations_AllItemsEnumerated#4" {
    try single(true, true);
}
fn dual(same: bool) !void {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try Buffer.init(&g, .{});
    const src = &b.output;
    for (0..11) |i| {
        var left = try io.concurrent(Source.receive, .{ src, io });
        defer _ = left.cancel(io) catch null;
        var right = try io.concurrent(Source.receive, .{ if (same) src else &b.output, io });
        defer _ = right.cancel(io) catch null;
        if (i == 10) {
            b.node.complete();
            try t.expectError(error.Closed, left.await(io));
            try t.expectError(error.Closed, right.await(io));
        } else {
            try b.input.post(@intCast(i));
            try b.input.post(@intCast(2 * i));
            const a = try left.await(io);
            const c = try right.await(io);
            try t.expectEqual(i, @min(a, c));
            try t.expectEqual(2 * i, @max(a, c));
        }
    }
}
// DIFF: two independent receives borrow the same underlying source.
test "DataflowBlockExtensionTests.ReceiveAllAsync_DualConcurrentEnumeration_AllItemsEnumerated#1" {
    try dual(false);
}
// DIFF: no separate enumerable identity; two independent receives share the source.
test "DataflowBlockExtensionTests.ReceiveAllAsync_DualConcurrentEnumeration_AllItemsEnumerated#2" {
    try dual(true);
}
fn before(data: bool) !void {
    const Reader = struct {
        fn run(source: *Source, ready: *std.Io.Event, gate: *std.Io.Event) !u32 {
            ready.set(io);
            gate.waitTimeout(io, limit) catch |err| switch (err) {
                error.Canceled => io.recancel(),
                else => return err,
            };
            return source.receive(io);
        }
    };
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try Buffer.init(&g, .{});
    if (data) try b.input.post(42);
    var ready: std.Io.Event = .unset;
    var gate: std.Io.Event = .unset;
    var f = try io.concurrent(Reader.run, .{ &b.output, &ready, &gate });
    defer _ = f.cancel(io) catch null;
    try ready.waitTimeout(io, limit);
    const result = f.cancel(io);
    try t.expectError(error.Canceled, result);
    if (data) try t.expectEqual(42, b.output.tryReceive().?);
}
// DIFF: cancel before entering receive, not via a token on the enumerable.
test "DataflowBlockExtensionTests.ReceiveAllAsync_CanceledBeforeMoveNextAsync_Throws#1" {
    try before(false);
}
test "DataflowBlockExtensionTests.ReceiveAllAsync_CanceledBeforeMoveNextAsync_Throws#2" {
    try before(true);
}
// DIFF: a canceled future terminates only that wait, not subsequent reads from the port.
test "DataflowBlockExtensionTests.ReceiveAllAsync_CanceledAfterMoveNextAsync_Throws" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try Buffer.init(&g, .{});
    var f = try io.concurrent(Source.receive, .{ &b.output, io });
    try t.expectError(error.Canceled, f.cancel(io));
    try b.input.post(42);
    try t.expectEqual(42, b.output.tryReceive().?);
}
