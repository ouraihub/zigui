const std = @import("std");
const df = @import("zigui_dataflow");
const t = std.testing;
const io = t.io;
const limit: std.Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } };
const Buffer = df.BufferBlock(u32);
fn Batch(comptime size: usize) type {
    return df.BatchBlock(u32, size);
}

test "BatchBlockTests.TestCtor" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    inline for (.{ 1, 2, 5 }) |size| {
        const b = try Batch(size).init(&g, .{});
        for (0..size) |i| {
            try t.expect(b.output.tryReceive() == null);
            try b.input.post(@intCast(i));
        }
        try t.expectEqual(size, b.output.tryReceive().?.len);
    }
}
// DIFF: size zero is a compile error; capacity is checked at init.
test "BatchBlockTests.TestArgumentExceptions" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    try t.expectError(error.InvalidOptions, Batch(3).init(&g, .{ .capacity = 2 }));
    try t.expectError(error.InvalidOptions, Batch(3).init(&g, .{ .max_groups = 0 }));
}
test "BatchBlockTests.TestOfferMessage" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    for ([_]bool{ true, false }) |linked| {
        const b = try Batch(2).init(&g, .{});
        const src = try Buffer.init(&g, .{});
        if (linked) _ = try src.output.linkTo(&b.input, .{});
        const input = if (linked) &src.input else &b.input;
        for (0..4) |i| try t.expectEqual(df.Offer.accepted, try input.offerMessage(.{ .id = @intCast(i + 1) }, @intCast(i), null, false));
        try t.expectEqualSlices(u32, &.{ 0, 1 }, b.output.tryReceive().?.slice());
        try t.expectEqualSlices(u32, &.{ 2, 3 }, b.output.tryReceive().?.slice());
        b.node.complete();
        try t.expectError(error.Closed, b.input.post(4));
        try b.node.completion.waitTimeout(io, limit);
    }
}
test "BatchBlockTests.TestPost" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    for ([_]usize{ 1, 16 }) |capacity| {
        const b = try Batch(1).init(&g, .{ .capacity = capacity });
        try b.input.post(42);
        if (capacity == 1) try t.expectError(error.Full, b.input.post(43));
        try t.expectEqual(42, b.output.tryReceive().?.items[0]);
        b.node.complete();
        try t.expectError(error.Closed, b.input.post(44));
    }
}
test "BatchBlockTests.TestCompletionTask" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try Batch(2).init(&g, .{});
    const done = &b.node.completion;
    try t.expect(!done.finished());
    b.input.complete();
    try done.waitTimeout(io, limit);
    try t.expectEqual(df.Status.completed, done.status());
}
test "BatchBlockTests.TestLinkToOptions" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    for ([_]bool{ true, false }) |append| {
        const b = try Batch(1).init(&g, .{});
        const Sink = df.BufferBlock(Batch(1).Output);
        var targets: [2]*Sink = undefined;
        for (&targets) |*s| {
            s.* = try Sink.init(&g, .{});
            _ = try b.output.linkTo(&s.*.input, .{ .append = append, .max_messages = 1 });
        }
        try b.input.post(0);
        try b.input.post(1);
        b.node.complete();
        try b.node.completion.waitTimeout(io, limit);
        for (targets, 0..) |dest, i| try t.expectEqual(if (append) i else 1 - i, dest.output.tryReceive().?.items[0]);
    }
}
// DIFF: predicate matching happens before committing a reservation.
test "BatchBlockTests.TestReceives" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try Batch(1).init(&g, .{});
    for (0..5) |i| try b.input.post(@intCast(i));
    for (0..5) |i| {
        const r = b.output.reserve().?;
        try t.expect(r.value.items[0] != i + 1);
        r.release();
        try t.expectEqual(i, b.output.tryReceive().?.items[0]);
    }
    try t.expect(b.output.tryReceive() == null);
}
test "BatchBlockTests.TestBoundedReceives" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try Batch(1).init(&g, .{ .capacity = 1 });
    try b.input.post(0);
    for (1..6) |i| {
        try t.expectError(error.Full, b.input.post(@intCast(i)));
        var f = try io.concurrent(df.Target(u32).sendTimeout, .{ &b.input, io, @as(u32, @intCast(i)), limit });
        defer f.cancel(io) catch {};
        try t.expectEqual(i - 1, b.output.tryReceive().?.items[0]);
        try f.await(io);
    }
    try t.expectEqual(5, b.output.tryReceive().?.items[0]);
}
fn producer(input: *df.Target(u32)) !void {
    defer input.complete();
    for (0..100) |i| try input.sendTimeout(io, @intCast(i), limit);
}
test "BatchBlockTests.TestProducerConsumer" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try Batch(4).init(&g, .{ .capacity = 5 });
    var f = try io.concurrent(producer, .{&b.input});
    defer f.cancel(io) catch {};
    for (0..25) |k| {
        const v = try b.output.receive(io);
        for (v.slice(), 0..) |item, i| try t.expectEqual(k * 4 + i, item);
        try t.expectEqual(4, v.len);
    }
    try f.await(io);
    try b.node.completion.waitTimeout(io, limit);
}
test "BatchBlockTests.TestReserveReleaseConsume" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try Batch(2).init(&g, .{});
    try b.input.post(1);
    try b.input.post(2);
    const held = b.output.reserve().?;
    try t.expect(b.output.tryReceive() == null);
    held.release();
    const next = b.output.reserve().?;
    try t.expectError(error.InvalidReservation, held.consume());
    const v = try next.consume();
    try t.expectEqualSlices(u32, &.{ 1, 2 }, v.slice());
    try t.expect(b.output.tryReceive() == null);
}
test "BatchBlockTests.TestNonGreedy" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try Batch(2).init(&g, .{ .greedy = false });
    const src = try Buffer.init(&g, .{});
    _ = try src.output.linkTo(&b.input, .{});
    for (0..10) |i| {
        try src.input.post(@intCast(i + 1));
        try t.expectEqual(1, src.node.metrics().queued);
        try t.expect(b.output.tryReceive() == null);
        try b.input.sendTimeout(io, @intCast(i + 3), limit);
        const pair = b.output.tryReceive().?;
        try t.expectEqual(i + 1, pair.items[0]);
        try t.expectEqual(i + 3, pair.items[1]);
    }
}
test "BatchBlockTests.TestGreedyFromPosts" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try Batch(3).init(&g, .{});
    for ([_]u32{ 9, 8, 7 }) |v| try b.input.post(v);
    try t.expectEqualSlices(u32, &.{ 9, 8, 7 }, b.output.tryReceive().?.slice());
}
test "BatchBlockTests.TestMultipleNonGreedyFromSources" {
    inline for (.{ 1, 2, 5 }) |size| {
        var g = df.Graph.init(t.allocator, io);
        defer g.deinit();
        const b = try Batch(size).init(&g, .{ .greedy = false });
        var sources: [size]*Buffer = undefined;
        for (&sources) |*p| {
            p.* = try Buffer.init(&g, .{});
            _ = try p.*.output.linkTo(&b.input, .{});
        }
        for (0..10) |i| {
            for (sources) |p| try p.input.post(@intCast(i));
            const out = b.output.tryReceive().?;
            try t.expectEqual(size, out.len);
            for (out.slice()) |v| try t.expectEqual(i, v);
        }
    }
}
// DIFF: small bounded set of pending futures, instead of 100 tasks and an unbounded variant.
test "BatchBlockTests.TestBoundedCapacityFromSends" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    for ([_]bool{ true, false }) |greedy| {
        const b = try Batch(2).init(&g, .{ .capacity = 3, .greedy = greedy });
        if (greedy) for (0..3) |_| try b.input.post(0);
        var f = try io.concurrent(df.Target(u32).sendTimeout, .{ &b.input, io, 5, limit });
        b.node.fault(error.BadCast);
        try t.expectError(error.Closed, f.await(io));
        try t.expectError(error.Faulted, b.node.completion.waitTimeout(io, limit));
        try t.expectEqual(error.BadCast, b.node.completion.cause().?);
    }
}
test "BatchBlockTests.TestBatchingFromSubsetOfSources" {
    inline for (.{ 1, 2, 5 }) |size| {
        for ([_]bool{ false, true }) |greedy| {
            var g = df.Graph.init(t.allocator, io);
            defer g.deinit();
            const b = try Batch(size).init(&g, .{ .greedy = greedy, .capacity = size * 5 });
            for (0..size * 5) |_| {
                const source = try Buffer.init(&g, .{});
                _ = try source.output.linkTo(&b.input, .{});
                try source.input.post(1);
            }
            for (0..5) |_| {
                const out = b.output.tryReceive().?;
                try t.expectEqual(size, out.len);
                try t.expect(std.mem.allEqual(u32, out.slice(), 1));
            }
        }
    }
}
test "BatchBlockTests.TestNonGreedyLostMessages" {
    inline for (.{ 2, 5 }) |size| {
        var g = df.Graph.init(t.allocator, io);
        defer g.deinit();
        const b = try Batch(size).init(&g, .{ .greedy = false });
        const other = try Buffer.init(&g, .{});
        for (1..size) |_| {
            const src = try Buffer.init(&g, .{});
            _ = try src.output.linkTo(&b.input, .{});
            _ = try src.output.linkTo(&other.input, .{});
            try src.input.post(42);
            try t.expectEqual(42, other.output.tryReceive().?);
        }
        for (0..size) |_| {
            const src = try Buffer.init(&g, .{});
            _ = try src.output.linkTo(&b.input, .{});
            try src.input.post(43);
            src.node.complete();
        }
        const result = b.output.tryReceive().?;
        try t.expectEqual(size, result.len);
        try t.expect(std.mem.allEqual(u32, result.slice(), 43));
        b.input.complete();
        try b.node.completion.waitTimeout(io, limit);
    }
}
test "BatchBlockTests.TestPrecancellation" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try Batch(42).init(&g, .{ .capacity = 42, .max_groups = 1, .initially_canceled = true });
    try t.expectError(error.Closed, b.input.post(1));
    try t.expectError(error.Closed, b.input.send(io, 2));
    b.node.complete();
    try t.expectError(error.Canceled, b.node.completion.waitTimeout(io, limit));
}
test "BatchBlockTests.TestFaultingAndCancellation" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    for ([_]bool{ true, false }) |fault| {
        const b = try Batch(1).init(&g, .{});
        for (0..4) |i| try b.input.post(@intCast(i));
        for (0..2) |i| try t.expectEqual(i, b.output.tryReceive().?.items[0]);
        if (fault) b.node.fault(error.Device) else b.node.cancel();
        try t.expectError(if (fault) error.Faulted else error.Canceled, b.node.completion.waitTimeout(io, limit));
        try t.expect(b.output.tryReceive() == null);
    }
}
test "BatchBlockTests.TestCompletionWithBufferedItems" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try Batch(5).init(&g, .{});
    for (0..3) |i| try b.input.post(@intCast(i));
    b.input.complete();
    try t.expectEqualSlices(u32, &.{ 0, 1, 2 }, b.output.tryReceive().?.slice());
    try b.node.completion.waitTimeout(io, limit);
}
test "BatchBlockTests.TestMaxNumberOfGroups" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    for ([_]bool{ true, false }) |greedy| {
        const b = try Batch(2).init(&g, .{ .max_groups = 2, .greedy = greedy });
        for (0..4) |i| {
            const s = try Buffer.init(&g, .{});
            _ = try s.output.linkTo(&b.input, .{});
            try s.input.post(@intCast(i));
        }
        try t.expectError(error.Closed, b.input.send(io, 5));
        try t.expectEqualSlices(u32, &.{ 0, 1 }, b.output.tryReceive().?.slice());
        try t.expectEqualSlices(u32, &.{ 2, 3 }, b.output.tryReceive().?.slice());
        try b.node.completion.waitTimeout(io, limit);
    }
}
test "BatchBlockTests.TestTriggerBatch_Nop" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try Batch(1).init(&g, .{});
    b.triggerBatch();
    try b.input.post(3);
    b.triggerBatch();
    try t.expectEqual(3, b.output.tryReceive().?.items[0]);
    b.node.complete();
    b.triggerBatch();
    try t.expect(b.output.tryReceive() == null);
}
test "BatchBlockTests.TestTriggerBatch_VaryingBatchSizes" {
    inline for (.{ 2, 5 }) |size| {
        var g = df.Graph.init(t.allocator, io);
        defer g.deinit();
        for ([_]usize{ 1, size - 1 }) |n| {
            const b = try Batch(size).init(&g, .{});
            for (0..n) |i| try b.input.post(@intCast(i));
            try t.expect(b.output.tryReceive() == null);
            b.triggerBatch();
            try t.expectEqual(n, b.output.tryReceive().?.len);
            for (0..size) |i| {
                try t.expect(b.output.tryReceive() == null);
                try b.input.post(@intCast(i));
            }
            try t.expectEqual(size, b.output.tryReceive().?.len);
        }
    }
}
test "BatchBlockTests.TestTriggerBatch_Cancellation" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try Batch(3).init(&g, .{});
    try b.input.post(1);
    b.node.cancel();
    b.triggerBatch();
    try t.expect(b.output.tryReceive() == null);
}
test "BatchBlockTests.TestTriggerBatch_MaxNumberOfGroups" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try Batch(2).init(&g, .{ .max_groups = 2 });
    for (0..2) |_| {
        try b.input.post(1);
        b.triggerBatch();
    }
    try t.expectError(error.Closed, b.input.post(2));
    b.triggerBatch();
    for (0..2) |_| try t.expectEqualSlices(u32, &.{1}, b.output.tryReceive().?.slice());
    try b.node.completion.waitTimeout(io, limit);
}
test "BatchBlockTests.TestTriggerBatch_NonGreedyEmpty" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try Batch(3).init(&g, .{ .greedy = false });
    b.triggerBatch();
    try t.expect(b.output.tryReceive() == null);
}
test "BatchBlockTests.TestTriggerBatch_NonGreedy" {
    for (1..10) |n| {
        var g = df.Graph.init(t.allocator, io);
        defer g.deinit();
        const b = try Batch(10).init(&g, .{ .greedy = false });
        for (0..n) |i| {
            const src = try Buffer.init(&g, .{});
            _ = try src.output.linkTo(&b.input, .{});
            try src.input.post(@intCast(i));
        }
        try t.expect(b.output.tryReceive() == null);
        b.triggerBatch();
        const batch = b.output.tryReceive().?;
        try t.expectEqual(n, batch.len);
        for (batch.slice(), 0..) |v, i| try t.expectEqual(i, v);
        b.triggerBatch();
        try t.expect(b.output.tryReceive() == null);
    }
}
// DIFF: no worker for grouping. Unsupported scheduler is rejected before any messages enter.
test "BatchBlockTests.TestFaultyScheduler" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    var ctx: u8 = 0;
    const scheduler: df.Scheduler = .{ .context = &ctx, .spawn = struct {
        fn fail(_: *anyopaque, _: *const fn (*anyopaque) void, _: *anyopaque) df.InitError!std.Thread {
            return error.ConcurrencyUnavailable;
        }
    }.fail };
    try t.expectError(error.InvalidOptions, Batch(2).init(&g, .{ .greedy = false, .scheduler = scheduler }));
}
