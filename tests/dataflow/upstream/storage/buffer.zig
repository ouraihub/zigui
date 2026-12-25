const std = @import("std");
const df = @import("zigui_dataflow");
const h = @import("common.zig");
const t = std.testing;
const io = t.io;
const Buffer = df.BufferBlock(i32);
const capacities = [_]usize{ 16, 1 };

test "BufferBlockTests.TestCtor" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    for ([_]df.Options{ .{}, .{ .capacity = 1 } }) |options| {
        const b = try Buffer.init(&g, options);
        try t.expectEqual(0, b.node.metrics().queued);
        try t.expect(!b.node.completion.finished());
        try t.expect(b.output.tryReceive() == null);
        b.node.cancel();
        try t.expectEqual(0, b.node.metrics().queued);
        try t.expectError(error.Canceled, b.node.completion.waitTimeout(io, h.limit));
    }
}

test "BufferBlockTests.TestArgumentExceptions" {
    try h.arguments(Buffer);
}

test "BufferBlockTests.TestOfferMessage" {
    try h.offerMessage(Buffer);
}

test "BufferBlockTests.TestPost" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    for (capacities) |capacity| {
        const b = try Buffer.init(&g, .{ .capacity = capacity });
        try b.input.post(0);
        b.node.complete();
        try t.expectError(error.Closed, b.input.post(0));
        try t.expectEqual(0, b.output.tryReceive().?);
        try b.node.completion.waitTimeout(io, h.limit);
    }
}

test "BufferBlockTests.TestCompletionTask" {
    try h.completion(Buffer);
}

test "BufferBlockTests.TestLinkToOptions" {
    for (h.flags) |append| {
        var g = df.Graph.init(t.allocator, io);
        defer g.deinit();
        const b = try Buffer.init(&g, .{});
        var targets: [3]*Buffer = undefined;
        for (&targets) |*target| {
            target.* = try Buffer.init(&g, .{});
            _ = try b.output.linkTo(&target.*.input, .{ .max_messages = 1, .append = append });
        }
        for (0..targets.len) |i| try b.input.post(@intCast(i));
        b.node.complete();
        try b.node.completion.waitTimeout(io, h.limit);
        for (targets, 0..) |target, i| {
            const expected: i32 = @intCast(if (append) i else targets.len - i - 1);
            try t.expectEqual(expected, target.output.tryReceive().?);
            try t.expect(target.output.tryReceive() == null);
        }
    }
}

fn drain(b: *Buffer, values: []i32) usize {
    return b.output.tryReceiveAll(values).len;
}
test "BufferBlockTests.TestReceives" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    for (0..3) |mode| {
        const b = try Buffer.init(&g, .{});
        const values = [_]i32{ 0, 1, 2, 3, 4 };
        for (values) |value| try b.input.post(value);
        switch (mode) {
            0 => {
                var got: [5]i32 = undefined;
                try t.expectEqual(values.len, drain(b, &got));
                try t.expectEqualSlices(i32, &values, &got);
                try t.expectEqual(0, drain(b, &got));
            },
            1 => for (values) |value| try t.expectEqual(value, b.output.tryReceive().?),
            else => {
                inline for (values) |value| {
                    try t.expect(b.output.tryReceiveIf(h.matches(value + 1)) == null);
                    try t.expectEqual(value, b.output.tryReceiveIf(h.matches(value)).?);
                }
            },
        }
        try t.expect(b.output.tryReceive() == null);
    }
}

test "BufferBlockTests.TestBoundedReceives" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    for (0..4) |mode| {
        const b = try Buffer.init(&g, .{ .capacity = 1 });
        const dest = try Buffer.init(&g, .{});
        try b.input.post(0);
        inline for ([_]i32{ 1, 2, 3, 4, 5 }) |i| {
            var send = try io.concurrent(df.Target(i32).sendTimeout, .{ &b.input, io, i, h.limit });
            defer send.cancel(io) catch {};
            try t.expectEqual(1, b.node.metrics().queued);
            switch (mode) {
                0 => {
                    var got: [1]i32 = undefined;
                    try t.expectEqual(1, drain(b, &got));
                    try t.expectEqual(i - 1, got[0]);
                },
                1 => try t.expectEqual(i - 1, b.output.tryReceive().?),
                2 => {
                    try h.filtered(&b.output, dest, i, false);
                    try h.filtered(&b.output, dest, i - 1, true);
                },
                else => try t.expectEqual(i - 1, try b.output.receive(io)),
            }
            try send.await(io);
        }
        b.node.complete();
        try t.expectEqual(5, try b.output.receive(io));
        try b.node.completion.waitTimeout(io, h.limit);
    }
}

// DIFF: the closing edge has an explicit quota even when the queue is full.
test "BufferBlockTests.TestCircularLinking" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    for (1..4) |capacity| {
        const b = try Buffer.init(&g, .{ .capacity = capacity });
        for (0..capacity) |i| try b.input.post(@intCast(i));
        const cycle = try b.output.linkTo(&b.input, .{ .max_messages = 1 });
        cycle.unlink();
        try t.expectEqual(capacity, b.node.metrics().queued);
        for (0..capacity) |i| try t.expectEqual(@as(i32, @intCast(i)), b.output.tryReceive().?);
    }
}

fn produce(b: *Buffer) !void {
    defer b.node.complete();
    for (0..100) |i| try b.input.sendTimeout(io, @intCast(i), h.limit);
}

test "BufferBlockTests.TestProducerConsumer" {
    for ([_]usize{ 100, 1, 2 }) |capacity| {
        var g = df.Graph.init(t.allocator, io);
        defer g.deinit();
        const b = try Buffer.init(&g, .{ .capacity = capacity });
        var producer = try io.concurrent(produce, .{b});
        defer producer.cancel(io) catch {};
        for (0..100) |i| try t.expectEqual(@as(i32, @intCast(i)), try b.output.receive(io));
        try producer.await(io);
        try t.expectError(error.Closed, b.output.receive(io));
        try b.node.completion.waitTimeout(io, h.limit);
    }
}

const Send = struct {
    started: std.Io.Event = .unset,
    const Result = (df.SendError || error{Timeout})!void;
    fn run(self: *@This(), b: *Buffer, value: i32) Result {
        self.started.set(io);
        try b.input.sendTimeout(io, value, h.limit);
    }
};

// DIFF: Full FIFO sends wait for space rather than returning a postponed message handle.
test "BufferBlockTests.TestMessagePostponement" {
    for ([_]usize{ 1, 3 }) |capacity| {
        var g = df.Graph.init(t.allocator, io);
        defer g.deinit();
        const b = try Buffer.init(&g, .{ .capacity = capacity });
        for (0..capacity) |i| try b.input.sendTimeout(io, @intCast(i), h.limit);
        var senders: [10]Send = @splat(.{});
        var sends: [10]std.Io.Future(Send.Result) = undefined;
        var started: usize = 0;
        defer for (sends[0..started]) |*send| {
            send.cancel(io) catch {};
        };
        for (&senders, &sends, 0..) |*sender, *send, i| {
            send.* = try io.concurrent(Send.run, .{ sender, b, @as(i32, @intCast(capacity + i)) });
            started += 1;
            try sender.started.waitTimeout(io, h.limit);
        }
        b.node.complete();
        for (&sends) |*send| try t.expectError(error.Closed, send.await(io));
        try t.expectEqual(capacity, b.node.metrics().accepted);
        for (0..capacity) |i| try t.expectEqual(@as(i32, @intCast(i)), b.output.tryReceive().?);
        try b.node.completion.waitTimeout(io, h.limit);
    }
}

// DIFF: An exclusive handle replaces target-specific message headers; a stale consume fails and release is idempotent.
test "BufferBlockTests.TestReserveReleaseConsume" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    for ([_]i32{ 1, 2 }) |value| {
        const b = try Buffer.init(&g, .{});
        const full = try Buffer.init(&g, .{ .capacity = 1 });
        try full.input.post(99);
        try b.input.post(value);
        _ = try b.output.linkTo(&full.input, .{});
        const handle = b.output.reserve().?;
        try t.expect(b.output.reserve() == null);
        try t.expect(b.output.tryReceive() == null);
        if (value == 1) {
            handle.release();
            try t.expectEqual(value, b.output.tryReceive().?);
        } else {
            try t.expectEqual(value, try handle.consume());
        }
        try t.expectError(error.InvalidReservation, handle.consume());
        try t.expectEqual(99, full.output.tryReceive().?);
        try t.expect(full.output.tryReceive() == null);
    }
}

// DIFF: No direct ConsumeMessage(header, target); a NullTarget link consumes the released FIFO head.
test "BufferBlockTests.TestSourceCoreSpecifics" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try Buffer.init(&g, .{});
    try b.input.post(42);
    const handle = b.output.reserve().?;
    try t.expectEqual(42, handle.value);
    handle.release();
    const sink = try df.NullTarget(i32).init(&g);
    _ = try b.output.linkTo(&sink.input, .{});
    try t.expectEqual(1, sink.node.metrics().accepted);
    try t.expectEqual(0, b.node.metrics().queued);
}

test "BufferBlockTests.TestOutputAvailableAsyncAfterTryReceiveAll" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    for (0..10) |_| {
        const b = try df.BufferBlock(?*u8).init(&g, .{});
        try b.input.post(null);
        var items: [2]?*u8 = undefined;
        try t.expectEqual(1, b.output.tryReceiveAll(&items).len);
        try t.expect(items[0] == null);
        var ready = try io.concurrent(df.Source(?*u8).outputAvailable, .{ &b.output, io, h.limit });
        try b.input.post(null);
        try t.expect(try ready.await(io));
        try t.expectEqual(1, b.output.tryReceiveAll(&items).len);
    }
}

test "BufferBlockTests.TestCountZeroAtCompletion" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    for (h.flags) |fault| {
        const b = try Buffer.init(&g, .{});
        try b.input.post(1);
        try h.abort(&b.node, fault);
        try t.expectEqual(0, b.node.metrics().queued);
        try t.expect(b.output.tryReceive() == null);
    }
}

test "BufferBlockTests.TestCount" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try Buffer.init(&g, .{});
    for (1..11) |i| {
        try b.input.post(@intCast(i));
        try t.expectEqual(i, b.node.metrics().queued);
    }
    for (1..11) |i| {
        try t.expectEqual(@as(i32, @intCast(i)), b.output.tryReceive().?);
        try t.expectEqual(10 - i, b.node.metrics().queued);
    }
}

fn chain(all_first: bool) !void {
    for (h.flags) |post| {
        var g = df.Graph.init(t.allocator, io);
        defer g.deinit();
        const head = try Buffer.init(&g, .{});
        var tail = head;
        for (1..4) |_| {
            const next = try Buffer.init(&g, .{});
            _ = try tail.output.linkTo(&next.input, .{ .propagate_completion = true });
            tail = next;
        }
        for (0..10) |i| {
            const value: i32 = @intCast(i);
            if (post) try head.input.post(value) else try head.input.sendTimeout(io, value, h.limit);
            if (!all_first) try t.expectEqual(value, tail.output.tryReceive().?);
        }
        head.node.complete();
        if (all_first) {
            for (0..10) |i| try t.expectEqual(@as(i32, @intCast(i)), tail.output.tryReceive().?);
        }
        try tail.node.completion.waitTimeout(io, h.limit);
    }
}

test "BufferBlockTests.TestChainedSendReceive" {
    try chain(false);
}

test "BufferBlockTests.TestSendAllThenReceive" {
    try chain(true);
}

test "BufferBlockTests.TestPrecanceled" {
    try h.cancellation(Buffer);
}

// DIFF: Concurrent sends have no launch-order guarantee, so sequence the first two and abort with the last two outstanding.
test "BufferBlockTests.TestFaultingAndCancellation" {
    for (capacities) |capacity| {
        for (h.flags) |fault| {
            var g = df.Graph.init(t.allocator, io);
            defer g.deinit();
            const b = try Buffer.init(&g, .{ .capacity = capacity });
            try b.input.sendTimeout(io, 0, h.limit);
            var second = try io.concurrent(df.Target(i32).sendTimeout, .{ &b.input, io, 1, h.limit });
            defer second.cancel(io) catch {};
            try t.expectEqual(0, try b.output.receive(io));
            try second.await(io);
            try t.expectEqual(1, try b.output.receive(io));
            try b.input.sendTimeout(io, 2, h.limit);
            var sender: Send = .{};
            var last = try io.concurrent(Send.run, .{ &sender, b, 3 });
            defer last.cancel(io) catch {};
            try sender.started.waitTimeout(io, h.limit);
            if (capacity > 1) try last.await(io);
            try h.abort(&b.node, fault);
            if (capacity == 1) try t.expectError(error.Closed, last.await(io));
            try t.expectEqual(0, b.node.metrics().queued);
            try t.expectEqual(if (capacity == 1) @as(u64, 1) else 2, b.node.metrics().dropped);
        }
    }
}

// DIFF: Storage rejects schedulers at construction rather than faulting when it queues work.
test "BufferBlockTests.TestFaultyScheduler" {
    try h.faultyScheduler(Buffer);
}

// DIFF: Fault propagation cannot throw from a target; check that late linking transfers the original cause.
test "BufferBlockTests.TestFaultyTarget" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const source = try Buffer.init(&g, .{});
    try h.abort(&source.node, true);
    const target = try Buffer.init(&g, .{});
    _ = try source.output.linkTo(&target.input, .{ .propagate_completion = true });
    try t.expectError(error.Faulted, target.node.completion.waitTimeout(io, h.limit));
    try t.expectEqual(error.InvalidCast, target.node.completion.cause().?);
}

// DIFF: Full FIFO targets decline rather than postpone; the source retries after a drain.
test "BufferBlockTests.TestMultiplePostponesFromSameSource" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const source = try Buffer.init(&g, .{});
    const target = try Buffer.init(&g, .{ .capacity = 1 });
    try target.input.post(1);
    try source.input.post(2);
    const first = try source.output.linkTo(&target.input, .{});
    try t.expectEqual(1, source.node.metrics().queued);
    first.unlink();
    _ = try source.output.linkTo(&target.input, .{});
    try t.expectEqual(1, source.node.metrics().queued);
    try t.expectEqual(1, target.output.tryReceive().?);
    try t.expectEqual(2, target.output.tryReceive().?);
    try t.expect(target.output.tryReceive() == null);
    try t.expectEqual(0, source.node.metrics().queued);
}

// DIFF: There is no CLR SynchronizationContext; block on the propagated completion with a bounded wait.
test "BufferBlockTests.TestSynchronousWaitForCompletionDoesNotDeadlock" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const first = try Buffer.init(&g, .{});
    const second = try Buffer.init(&g, .{});
    _ = try first.output.linkTo(&second.input, .{ .propagate_completion = true });
    try first.input.post(1);
    first.node.complete();
    try first.node.completion.waitTimeout(io, h.limit);
    try t.expectEqual(1, second.output.tryReceive().?);
    try second.node.completion.waitTimeout(io, h.limit);
}
