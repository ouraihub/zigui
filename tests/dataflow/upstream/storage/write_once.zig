const std = @import("std");
const df = @import("zigui_dataflow");
const h = @import("common.zig");
const retained = @import("retained.zig");
const t = std.testing;
const io = t.io;
const Once = df.WriteOnceBlock(i32);
const Buffer = df.BufferBlock(i32);

test "WriteOnceBlockTests.TestCtor" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    for (h.flags) |clone| {
        for ([_]df.Options{ .{}, .{ .capacity = 2 } }) |options| {
            const block = try Once.initClone(&g, options, if (clone) h.identity else null);
            try t.expect(!block.node.completion.finished());
            try t.expect(block.output.tryReceive() == null);
            try block.input.post(1);
            try t.expectEqual(1, block.output.tryReceive().?);
            try block.node.completion.waitTimeout(io, h.limit);
        }
    }
}

test "WriteOnceBlockTests.TestArgumentExceptions" {
    try h.arguments(Once);
}

fn reject(_: i32) bool {
    return false;
}

// DIFF: A delivered max_messages=1 edge unlinks before propagation; only the earlier targets retain a filtered edge.
test "WriteOnceBlockTests.TestLinkToOptions" {
    for (h.flags) |clone| {
        for (h.flags) |propagate| {
            for (h.flags) |append| {
                for ([_]?usize{ null, 1, 2 }) |quota| {
                    var g = df.Graph.init(t.allocator, io);
                    defer g.deinit();
                    const block = try Once.initClone(&g, .{}, if (clone) h.identity else null);
                    const options: df.Source(i32).LinkOptions = .{
                        .max_messages = quota,
                        .append = append,
                        .propagate_completion = propagate,
                    };
                    var filtered = options;
                    filtered.filter = reject;
                    var targets: [10]*Buffer = undefined;
                    for (&targets, 0..) |*target, i| {
                        target.* = try Buffer.init(&g, .{});
                        if (i == 5) try block.input.post(1);
                        if (i < 5) _ = try block.output.linkTo(&target.*.input, filtered);
                        _ = try block.output.linkTo(&target.*.input, options);
                    }
                    try block.node.completion.waitTimeout(io, h.limit);
                    for (targets, 0..) |target, i| {
                        try t.expectEqual(1, target.output.tryReceive().?);
                        try t.expect(target.output.tryReceive() == null);
                        if (propagate and (quota != 1 or i < 5)) {
                            try target.node.completion.waitTimeout(io, h.limit);
                        } else {
                            try t.expect(target.node.active());
                        }
                    }
                }
            }
        }
    }
}

test "WriteOnceBlockTests.TestOfferMessage" {
    try h.offerMessage(Once);
}

test "WriteOnceBlockTests.TestCompletionTask" {
    try h.completion(Once);
}

test "WriteOnceBlockTests.TestPost" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    for ([_]usize{ 16, 1, 2 }) |capacity| {
        const block = try Once.initClone(&g, .{ .capacity = capacity }, h.identity);
        try block.input.post(1);
        try t.expectError(error.Closed, block.input.post(2));
        try block.node.completion.waitTimeout(io, h.limit);
        try t.expectEqual(1, block.output.tryReceive().?);
    }
}

test "WriteOnceBlockTests.TestPostThenReceive" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const first = try Once.initClone(&g, .{}, h.identity);
    try first.input.post(10);
    for (11..15) |i| try t.expectError(error.Closed, first.input.post(@intCast(i)));
    try t.expectEqual(10, first.output.tryReceive().?);
    try first.node.completion.waitTimeout(io, h.limit);
    const second = try Once.init(&g, .{});
    try second.input.post(42);
    try t.expectEqual(42, second.output.tryReceive().?);
    try t.expectEqual(42, try second.output.receive(io));
    try second.node.completion.waitTimeout(io, h.limit);
}

test "WriteOnceBlockTests.TestReceiveThenPost" {
    try retained.receiveThenPost(Once);
}

test "WriteOnceBlockTests.TestTryReceiveWithFilter" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const block = try Once.init(&g, .{});
    const dest = try Buffer.init(&g, .{});
    try block.input.post(1);
    try t.expectEqual(1, block.output.tryReceive().?);
    try t.expect(block.output.tryReceiveIf(h.matches(0)) == null);
    try t.expectEqual(1, block.output.tryReceiveIf(h.matches(1)).?);
    try h.filtered(&block.output, dest, 1, true);
    try h.filtered(&block.output, dest, 0, false);
    try block.node.completion.waitTimeout(io, h.limit);
}

test "WriteOnceBlockTests.TestBroadcasting" {
    try retained.broadcasting(Once);
}

test "WriteOnceBlockTests.TestCancellationBeforeAndAfterCtor" {
    try h.cancellation(Once);
}

test "WriteOnceBlockTests.TestCloning" {
    try retained.cloning(Once);
}

test "WriteOnceBlockTests.TestReserveReleaseConsume" {
    try retained.reserve(Once);
}

test "WriteOnceBlockTests.TestFaultyTarget" {
    const Target = struct {
        fn fail(_: *anyopaque, _: i32) anyerror!void {
            return error.Format;
        }
    };
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const block = try Once.init(&g, .{});
    const target = try df.CustomTarget(i32).init(&g, Target.fail, &g);
    _ = try block.output.linkTo(&target.input, .{});
    try block.input.post(42);
    try t.expectError(error.Faulted, target.node.completion.waitTimeout(io, h.limit));
    try t.expectEqual(error.Format, target.node.completion.cause().?);
    try t.expectError(error.Faulted, block.node.completion.waitTimeout(io, h.limit));
    try t.expectEqual(error.Format, block.node.completion.cause().?);
}

// DIFF: Storage rejects schedulers at construction rather than faulting on a post.
test "WriteOnceBlockTests.TestFaultyScheduler" {
    try h.faultyScheduler(Once);
}
