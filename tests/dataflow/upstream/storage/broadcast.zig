const std = @import("std");
const df = @import("zigui_dataflow");
const h = @import("common.zig");
const retained = @import("retained.zig");
const t = std.testing;
const io = t.io;
const Broadcast = df.BroadcastBlock(i32);
const Buffer = df.BufferBlock(i32);

test "BroadcastBlockTests.TestCtor" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    for (h.flags) |clone| {
        for (h.flags) |cancel| {
            const b = try Broadcast.initClone(&g, .{}, if (clone) h.identity else null);
            if (cancel) b.node.cancel();
            try t.expectEqual(cancel, b.node.completion.finished());
            try t.expect(b.output.tryReceive() == null);
            if (cancel) try t.expectError(error.Canceled, b.node.completion.waitTimeout(io, h.limit));
        }
    }
}

test "BroadcastBlockTests.TestArgumentExceptions" {
    try h.arguments(Broadcast);
}

test "BroadcastBlockTests.TestPost" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try Broadcast.initClone(&g, .{}, h.identity);
    try b.input.post(1);
    b.node.complete();
    try t.expectError(error.Closed, b.input.post(2));
    try b.node.completion.waitTimeout(io, h.limit);
    try t.expectEqual(1, b.output.tryReceive().?);
}

test "BroadcastBlockTests.TestCompletionTask" {
    // The .NET 8 broadcast fixture also uses WriteOnceBlock here.
    try h.completion(df.WriteOnceBlock(i32));
    try h.completion(Broadcast);
}

test "BroadcastBlockTests.TestReceiveThenPost" {
    try retained.receiveThenPost(Broadcast);
}

test "BroadcastBlockTests.TestBroadcasting" {
    try retained.broadcasting(Broadcast);
}

test "BroadcastBlockTests.TestRepeatedReceives" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try Broadcast.init(&g, .{});
    const dest = try Buffer.init(&g, .{});
    try b.input.post(42);
    try t.expectEqual(42, try b.output.receive(io));
    for (0..3) |_| {
        try t.expectEqual(42, b.output.tryReceive().?);
        try t.expect(b.output.tryReceiveIf(h.matches(41)) == null);
        try t.expectEqual(42, b.output.tryReceiveIf(h.matches(42)).?);
        try h.filtered(&b.output, dest, 41, false);
        try h.filtered(&b.output, dest, 42, true);
    }
}

test "BroadcastBlockTests.TestLinkingAfterCompletion" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try Broadcast.initClone(&g, .{}, h.twice);
    try b.input.post(1);
    b.node.complete();
    try b.node.completion.waitTimeout(io, h.limit);
    const first = try Buffer.init(&g, .{});
    const second = try Buffer.init(&g, .{});
    const one = try b.output.linkTo(&first.input, .{});
    defer one.unlink();
    const two = try b.output.linkTo(&second.input, .{});
    defer two.unlink();
    try t.expectError(error.Closed, b.input.post(2));
    try t.expectEqual(2, first.output.tryReceive().?);
    try t.expectEqual(2, second.output.tryReceive().?);
}

test "BroadcastBlockTests.TestLinkingToCompleted" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try Broadcast.initClone(&g, .{}, h.twice);
    const target = try Buffer.init(&g, .{});
    _ = try b.output.linkTo(&target.input, .{});
    target.node.complete();
    try b.input.post(1);
    b.node.complete();
    try b.node.completion.waitTimeout(io, h.limit);
    try t.expectEqual(0, target.node.metrics().accepted);
    try t.expectEqual(2, b.output.tryReceive().?);
}

test "BroadcastBlockTests.TestCloning" {
    try retained.cloning(Broadcast);
}

test "BroadcastBlockTests.TestPrecancellation" {
    try h.cancellation(Broadcast);
}

test "BroadcastBlockTests.TestReserveReleaseConsume" {
    try retained.reserve(Broadcast);
}

// DIFF: Broadcast keeps one overwriteable slot, so all 40 sends can complete synchronously.
test "BroadcastBlockTests.TestBounding" {
    const Collector = struct {
        count: i32 = 0,
        fn record(ctx: *anyopaque, _: *const df.Token, value: i32) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (value != self.count) return error.OutOfOrder;
            self.count += 1;
        }
    };
    var result: Collector = .{};
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try Broadcast.init(&g, .{ .capacity = 1 });
    const target = try df.ActionBlock(i32).init(&g, .{ .capacity = 40 }, Collector.record, &result);
    _ = try b.output.linkTo(&target.input, .{ .propagate_completion = true });
    for (0..40) |i| try b.input.sendTimeout(io, @intCast(i), h.limit);
    b.node.complete();
    try target.node.completion.waitTimeout(io, h.limit);
    try t.expectEqual(40, result.count);
    try t.expectEqual(39, b.output.tryReceive().?);
}

// DIFF: Sends overwrite the retained value immediately and fault requires a non-null error.
test "BroadcastBlockTests.TestFaultingAndCancellation" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    for (h.flags) |fault| {
        const b = try Broadcast.init(&g, .{ .capacity = 2 });
        for (0..4) |i| try b.input.sendTimeout(io, @intCast(i), h.limit);
        try t.expectEqual(3, b.output.tryReceive().?);
        try h.abort(&b.node, fault);
        try t.expect(b.output.tryReceive() == null);
        try t.expectError(error.Closed, b.input.post(4));
    }
}

// DIFF: Storage rejects schedulers before either send, not when queueing the first task.
test "BroadcastBlockTests.TestFaultyScheduler" {
    try h.faultyScheduler(Broadcast);
}
