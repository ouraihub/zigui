const std = @import("std");
const df = @import("zigui_dataflow");
const t = std.testing;
const io = t.io;
const Buffer = df.BufferBlock(u32);
const Source = df.Source(u32);

test "DataflowBlockExtensionsTests.TestReceive_AlreadyAvailable" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try Buffer.init(&g, .{});
    for ([_]bool{ false, true }) |concurrent| {
        for (1..5) |v| try b.input.post(@intCast(v));
        for (1..5) |v| {
            const value = if (concurrent) blk: {
                var f = try io.concurrent(Source.receive, .{ &b.output, io });
                break :blk try f.await(io);
            } else try b.output.receiveTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(86400) } });
            try t.expectEqual(v, value);
            try t.expectEqual(4 - v, b.node.metrics().queued);
        }
    }
}

test "DataflowBlockExtensionsTests.TestReceive_NotYetAvailable" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try Buffer.init(&g, .{});
    for (1..5) |v| {
        var f = try io.concurrent(Source.receive, .{ &b.output, io });
        defer _ = f.cancel(io) catch null;
        try t.expectEqual(0, b.node.metrics().queued);
        try b.input.post(@intCast(v));
        try t.expectEqual(v, try f.await(io));
    }
    var pending: [4]Source.ReceiveRequest = @splat(.{});
    defer for (&pending) |*r| r.cancel();
    for (&pending) |*r| try b.output.receiveAsync(r);
    for (3..7) |v| try b.input.post(@intCast(v));
    for (&pending, 3..) |*r, v| try t.expectEqual(v, try r.wait(limit));
}

test "DataflowBlockExtensionsTests.TestReceive_Timeout" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try Buffer.init(&g, .{});
    try t.expectError(error.Timeout, b.output.receiveTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(1) } }));
    try b.input.post(9);
    try t.expectEqual(9, b.output.tryReceive().?);
}

test "DataflowBlockExtensionsTests.TestReceive_TimeoutZero" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try Buffer.init(&g, .{});
    const zero: std.Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(0) } };
    try t.expectError(error.Timeout, b.output.receiveTimeout(io, zero));
    try b.input.post(7);
    try t.expectEqual(7, try b.output.receiveTimeout(io, zero));
}

// DIFF: future cancellation is scoped to one wait, not a shared CancellationToken.
test "DataflowBlockExtensionsTests.TestReceive_Cancellation" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try Buffer.init(&g, .{});
    var canceled = try io.concurrent(Source.receive, .{ &b.output, io });
    try t.expectError(error.Canceled, canceled.cancel(io));
    var ready = try io.concurrent(Source.receive, .{ &b.output, io });
    defer _ = ready.cancel(io) catch null;
    try b.input.post(42);
    try t.expectEqual(42, try ready.await(io));
    try t.expectEqual(42, try ready.cancel(io));
}

test "DataflowBlockExtensionsTests.TestReceive_CanceledSource" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    for ([_]bool{ true, false }) |before| {
        const b = try Buffer.init(&g, .{});
        if (before) b.node.cancel();
        var f = try io.concurrent(Source.receive, .{ &b.output, io });
        if (!before) b.node.cancel();
        try t.expectError(error.Closed, f.await(io));
        try t.expectError(error.Closed, b.output.receive(io));
    }
}

test "DataflowBlockExtensionsTests.TestReceiveAsync_ManyInOrder" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try Buffer.init(&g, .{ .capacity = 100 });
    var readers: [100]Source.ReceiveRequest = @splat(.{});
    defer for (&readers) |*r| r.cancel();
    for (&readers) |*r| {
        try b.output.receiveAsync(r);
        try t.expect(!r.done.isSet());
    }
    for (0..100) |i| try b.input.post(@intCast(i));
    for (&readers, 0..) |*r, i| try t.expectEqual(i, try r.wait(limit));
}

test "timed out and canceled readers do not intercept a later message" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try Buffer.init(&g, .{});
    var readers: [4]Source.ReceiveRequest = @splat(.{});
    defer for (&readers) |*r| r.cancel();
    for (&readers) |*r| try b.output.receiveAsync(r);
    readers[1].cancel();
    try t.expectError(error.Canceled, readers[1].wait(limit));
    try t.expectError(error.Timeout, readers[0].wait(.{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(1) } }));
    try b.input.post(42);
    b.node.complete();
    try t.expectEqual(42, try readers[2].wait(limit));
    try t.expectError(error.Closed, readers[3].wait(limit));
}

// DIFF: an iterative drain replaces the CLR continuation chain.
test "DataflowBlockExtensionsTests.TestReceiveAsync_LongChain" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try Buffer.init(&g, .{ .capacity = 10000 });
    for (0..10000) |i| try b.input.post(@intCast(i));
    b.node.complete();
    for (0..10000) |i| try t.expectEqual(i, try b.output.receive(io));
    try t.expectError(error.Closed, b.output.receive(io));
}

const limit: std.Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } };
test "DataflowBlockExtensionsTests.TestOutputAvailableAsync_AvailabilityBeforeAfterData" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try Buffer.init(&g, .{});
    var available = try io.concurrent(Source.outputAvailable, .{ &b.output, io, limit });
    try b.input.post(42);
    try t.expect(try available.await(io));
    try t.expect(try b.output.outputAvailable(io, limit));
    const held = b.output.reserve().?;
    try t.expectEqual(1, b.node.metrics().queued);
    try t.expect(b.output.tryReceive() == null);
    held.release();
    try t.expectEqual(42, b.output.tryReceive().?);
}

test "DataflowBlockExtensionsTests.TestOutputAvailableAsync_NoDataAfterCompletion" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    for ([_]bool{ true, false }) |early| {
        const b = try Buffer.init(&g, .{});
        if (early) b.node.complete();
        var f = try io.concurrent(Source.outputAvailable, .{ &b.output, io, limit });
        if (!early) b.node.complete();
        try t.expect(!try f.await(io));
        try t.expect(b.output.reserve() == null);
    }
}

test "DataflowBlockExtensionsTests.TestOutputAvailableAsync_DataAfterCompletion" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    for ([_]bool{ true, false }) |data| {
        const b = try df.WriteOnceBlock(u32).init(&g, .{});
        if (data) try b.input.post(42) else b.node.complete();
        try t.expect(b.node.completion.finished());
        try t.expectEqual(data, try b.output.outputAvailable(io, limit));
        for (0..2) |_| try t.expectEqual(@as(?u32, if (data) 42 else null), b.output.tryReceive());
    }
}

test "DataflowBlockExtensionsTests.TestOutputAvailableAsync_LongSequence" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try Buffer.init(&g, .{});
    try b.input.post(42);
    for (0..10000) |_| try t.expect(try b.output.outputAvailable(io, limit));
    try t.expectEqual(42, b.output.tryReceive().?);
    try t.expect(b.output.tryReceive() == null);
}

test "DataflowBlockExtensionsTests.TestOutputAvailableAsync_Cancellation" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try Buffer.init(&g, .{});
    var f = try io.concurrent(Source.outputAvailable, .{ &b.output, io, limit });
    try t.expectError(error.Canceled, f.cancel(io));
    try b.input.post(7);
    try t.expectEqual(7, b.output.tryReceive().?);
}
