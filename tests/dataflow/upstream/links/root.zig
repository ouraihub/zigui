//! Port of DataflowBlockExtensionsTests linking, NullTarget, and send cases.
const std = @import("std");
const df = @import("zigui_dataflow");
const t = std.testing;
const io = t.io;
const limit: std.Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } };
const Buffer = df.BufferBlock(u32);

test "DataflowBlockExtensionsTests.TestNullTarget_NonNull" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const sink = try df.NullTarget(u32).init(&g);
    try t.expect(sink.node.active());
}

test "DataflowBlockExtensionsTests.TestNullTarget_OfferMessage" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const source = try Buffer.init(&g, .{});
    const sink = try df.NullTarget(u32).init(&g);
    _ = try source.output.linkTo(&sink.input, .{});
    try source.input.post(42);
    try t.expectEqual(1, sink.node.metrics().dropped);
}

test "DataflowBlockExtensionsTests.TestNullTarget_Completion" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const sink = try df.NullTarget(u32).init(&g);
    sink.input.complete();
    sink.node.complete();
    sink.node.fault(error.Unexpected);
    try t.expect(!sink.node.completion.finished());
    try sink.input.post(42);
    try t.expectEqual(1, sink.node.metrics().dropped);
}

// DIFF: Zig completion is per node; use two independently allocated sinks and distinct completion lifetimes.
test "DataflowBlockExtensionsTests.TestNullTarget_CompletionNoCaching" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const first = try df.NullTarget(u32).init(&g);
    const second = try df.NullTarget(u32).init(&g);
    try t.expect(&first.node.completion != &second.node.completion);
    first.node.cancel();
    try t.expectError(error.Canceled, first.node.completion.waitTimeout(io, limit));
    try t.expectEqual(df.Status.active, second.node.completion.status());
}

// DIFF: invalid option and graph ownership errors instead of null references.
test "DataflowBlockExtensionsTests.TestLinkTo_ArgumentValidation" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    var other = df.Graph.init(t.allocator, io);
    defer other.deinit();
    const src = try Buffer.init(&g, .{});
    const dest = try Buffer.init(&g, .{});
    const remote = try Buffer.init(&other, .{});
    try t.expectError(error.InvalidOptions, src.output.linkTo(&dest.input, .{ .max_messages = 0 }));
    try t.expectError(error.DifferentGraph, src.output.linkTo(&remote.input, .{}));
    try src.input.post(7);
    try t.expectEqual(7, src.output.tryReceive().?);
}

test "DataflowBlockExtensionsTests.TestLinkTo_TwoPhaseCommit" {
    const Join = df.JoinBlock(u32, u32);
    var join_graph = df.Graph.init(t.allocator, io);
    defer join_graph.deinit();
    const source1 = try Buffer.init(&join_graph, .{});
    const source2 = try Buffer.init(&join_graph, .{});
    const join = try Join.init(&join_graph, .{ .greedy = false, .max_groups = 1 });
    _ = try source1.output.linkTo(&join.inputs[0], .{ .propagate_completion = true });
    _ = try source2.output.linkTo(&join.inputs[1], .{ .propagate_completion = true });
    try source1.input.post(42);
    try source2.input.post(43);
    source1.node.complete();
    source2.node.complete();
    const pair = try join.output.receive(io);
    try t.expectEqual(42, pair[0]);
    try t.expectEqual(43, pair[1]);
}

test "DataflowBlockExtensionsTests.TestLinkTo_DoubleLinking" {
    const Join = df.JoinBlock(u32, u32);
    for ([_]bool{ false, true }) |greedy| for ([_]bool{ false, true }) |append| {
        var graph = df.Graph.init(t.allocator, io);
        defer graph.deinit();
        const source1 = try Buffer.init(&graph, .{});
        const source2 = try Buffer.init(&graph, .{});
        const join = try Join.init(&graph, .{ .greedy = greedy, .max_groups = 1 });
        const left = try source1.output.linkTo(&join.inputs[0], .{});
        _ = try source1.output.linkTo(&join.inputs[0], .{ .append = append });
        const right = try source2.output.linkTo(&join.inputs[1], .{});
        _ = try source2.output.linkTo(&join.inputs[1], .{ .append = append });
        left.unlink();
        right.unlink();
        try source1.input.post(42);
        try source2.input.post(43);
        const pair = try join.output.receive(io);
        try t.expectEqual(42, pair[0]);
        try t.expectEqual(43, pair[1]);
    };
}

test "DataflowBlockExtensionsTests.TestLinkTo_DoubleLinking_ValidPropagator" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const source = try Buffer.init(&g, .{});
    const target = try Buffer.init(&g, .{});
    const component = try df.Propagator(u32, u32).init(&target.input, &target.output);
    const first = try source.output.linkTo(component.input, .{});
    const second = try source.output.linkTo(component.input, .{});
    first.unlink();
    try source.input.post(2);
    try t.expectEqual(2, component.output.tryReceive().?);
    second.unlink();
    try source.input.post(3);
    try t.expectEqual(3, source.output.tryReceive().?);
}

test "DataflowBlockExtensionsTests.TestLinkTo_BasicLinking" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const source = try Buffer.init(&g, .{});
    const target = try Buffer.init(&g, .{});
    _ = try source.output.linkTo(&target.input, .{});
    try source.input.post(4);
    try t.expectEqual(4, target.output.tryReceive().?);
}

test "DataflowBlockExtensionsTests.TestLinkTo_Predicate" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const source = try Buffer.init(&g, .{});
    const target = try Buffer.init(&g, .{});
    const fallback = try Buffer.init(&g, .{});
    const only_even = struct {
        fn check(value: u32) bool {
            return value % 2 == 0;
        }
    }.check;
    _ = try source.output.linkTo(&target.input, .{ .filter = only_even });
    _ = try source.output.linkTo(&fallback.input, .{});
    try source.input.post(1);
    try source.input.post(2);
    try t.expectEqual(2, target.output.tryReceive().?);
    try t.expectEqual(1, fallback.output.tryReceive().?);
}

fn atMost(comptime maximum: u32) *const fn (u32) bool {
    return struct {
        fn matches(v: u32) bool {
            return v <= maximum;
        }
    }.matches;
}

test "DataflowBlockExtensionsTests.TestLinkTo_MaxMessages" {
    for (0..3) |mode| {
        var g = df.Graph.init(t.allocator, io);
        defer g.deinit();
        const source = try Buffer.init(&g, .{});
        const target = try Buffer.init(&g, .{});
        const fallback = try Buffer.init(&g, .{});
        const temp = if (mode == 2) try source.output.linkTo(&target.input, .{}) else null;
        _ = try source.output.linkTo(&target.input, .{ .max_messages = 3, .filter = if (mode == 1) atMost(100) else null });
        if (temp) |edge| edge.unlink();
        _ = try source.output.linkTo(&fallback.input, .{});
        for (0..5) |i| try source.input.post(@intCast(i));
        source.node.complete();
        try source.node.completion.waitTimeout(io, limit);
        for (0..3) |i| try t.expectEqual(i, target.output.tryReceive().?);
        for (3..5) |i| try t.expectEqual(i, fallback.output.tryReceive().?);
        try t.expect(target.output.tryReceive() == null and fallback.output.tryReceive() == null);
    }
}

test "DataflowBlockExtensionsTests.TestLinkTo_Append" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const source = try Buffer.init(&g, .{});
    const extra = try Buffer.init(&g, .{});
    var targets: [6]*Buffer = undefined;
    for (&targets) |*slot| slot.* = try Buffer.init(&g, .{});
    var temporary: [3]df.Source(u32).Link = undefined;
    inline for (.{ 2, 3, 4, 1, 0, 5 }, 0..) |index, i| {
        _ = try source.output.linkTo(&targets[index].input, .{
            .append = index >= 3,
            .filter = atMost(index),
            .propagate_completion = true,
        });
        if (i % 2 == 1) temporary[i / 2] = try source.output.linkTo(&extra.input, .{ .append = i == 3 });
    }
    for (0..3) |i| temporary[2 - i].unlink();
    for (0..6) |i| try source.input.post(@intCast(i));
    source.node.complete();
    for (targets, 0..) |dest, i| {
        try t.expectEqual(i, dest.output.tryReceive().?);
        try dest.node.completion.waitTimeout(io, limit);
    }
    try t.expect(extra.output.tryReceive() == null);
}

// DIFF: fault propagation preserves the original cause rather than an AggregateException wrapper.
test "DataflowBlockExtensionsTests.TestLinkTo_PropagateCompletion" {
    for ([_]bool{ false, true }) |fault| {
        var g = df.Graph.init(t.allocator, io);
        defer g.deinit();
        const source = try Buffer.init(&g, .{});
        const target = try Buffer.init(&g, .{});
        _ = try source.output.linkTo(&target.input, .{ .propagate_completion = true });
        if (fault) {
            source.node.fault(error.InvalidOperation);
            try t.expectError(error.Faulted, target.node.completion.waitTimeout(io, limit));
            try t.expectEqual(error.InvalidOperation, target.node.completion.cause().?);
        } else {
            source.node.complete();
            try target.node.completion.waitTimeout(io, limit);
            try t.expectEqual(df.Status.completed, target.node.completion.status());
        }
    }
}

test "DataflowBlockExtensionsTests.TestSendAsync_Immediate" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const target = try Buffer.init(&g, .{});
    try target.input.send(io, 42);
    try t.expectEqual(42, target.output.tryReceive().?);
    target.node.complete();
    try t.expectError(error.Closed, target.input.send(io, 42));
}

test "DataflowBlockExtensionsTests.TestSendAsync_DelayedConsume" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const target = try Buffer.init(&g, .{ .capacity = 1 });
    try target.input.post(1);
    var send = try io.concurrent(df.Target(u32).sendTimeout, .{ &target.input, io, 2, limit });
    defer send.cancel(io) catch {};
    try t.expectEqual(1, target.output.tryReceive().?);
    try send.await(io);
    try t.expectEqual(2, target.output.tryReceive().?);
    try target.input.post(9);
    var closed = try io.concurrent(df.Target(u32).send, .{ &target.input, io, 3 });
    target.node.complete();
    try t.expectError(error.Closed, closed.await(io));
    try t.expectEqual(9, target.output.tryReceive().?);
}

test "DataflowBlockExtensionsTests.TestSendAsync_Canceled" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const target = try Buffer.init(&g, .{ .capacity = 1 });
    try target.input.post(1);
    var send = try io.concurrent(df.Target(u32).send, .{ &target.input, io, 2 });
    try t.expectError(error.Canceled, send.cancel(io));
    try t.expectEqual(1, target.output.tryReceive().?);
    try t.expect(target.output.tryReceive() == null);
}
