const std = @import("std");
const df = @import("zigui_dataflow");
const t = std.testing;
const io = t.io;
const limit: std.Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } };
const J = df.BatchedJoinBlock(u32, u32, 3);
const J3 = df.BatchedJoinBlock3(u32, u32, u32, 3);
const One = df.BatchedJoinBlock(u32, u32, 1);
const One3 = df.BatchedJoinBlock3(u32, u32, u32, 1);

test "BatchedJoinBlockTests.TestCtor" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    inline for (.{ J, J3 }) |Block| {
        const b = try Block.init(&g, .{});
        try b.inputs[0].post(1);
        try b.inputs[1].post(2);
        try t.expect(b.output.tryReceive() == null);
        try b.inputs[0].post(3);
        try t.expectEqualSlices(u32, &.{ 1, 3 }, b.output.tryReceive().?[0].slice());
    }
}
// DIFF: accepts a finite capacity >= batch size, whereas TPL rejects bounded BatchedJoin entirely.
test "BatchedJoinBlockTests.TestArgumentExceptions" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    inline for (.{ J, J3 }) |Block| {
        try t.expectError(error.InvalidOptions, Block.init(&g, .{ .greedy = false }));
        try t.expectError(error.InvalidOptions, Block.init(&g, .{ .capacity = 2 }));
        const b = try Block.init(&g, .{ .capacity = 3 });
        for (0..3) |_| try b.inputs[0].post(42);
        try t.expectError(error.Full, b.inputs[1].post(43));
    }
}
// DIFF: all ports observe one shared completion, not separate unsupported Task properties.
test "BatchedJoinBlockTests.TestCompletionTask" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    inline for (.{ J, J3 }) |Block| {
        const b = try Block.init(&g, .{});
        const done = &b.inputs[0].node.completion;
        try t.expect(!done.finished());
        b.node.complete();
        try done.waitTimeout(io, limit);
        try t.expectEqual(df.Status.completed, b.node.completion.status());
    }
}
fn round(comptime Block: type, all: bool) !void {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try Block.init(&g, .{});
    const n = b.inputs.len;
    for (0..4) |k| {
        for (0..3) |i| {
            inline for (&b.inputs, 0..) |*p, j| if (j == i % n) {
                try p.post(@intCast(3 * k + i));
            };
        }
        if (!all) try check(b, k);
    }
    if (all) for (0..4) |k| try check(b, k);
    try t.expect(b.output.tryReceive() == null);
}
fn check(b: anytype, k: usize) !void {
    const v = b.output.tryReceive().?;
    inline for (v, 0..) |part, i| {
        try t.expectEqual(if (v.len == 2 and i == 0) @as(usize, 2) else 1, part.len);
        for (part.slice(), 0..) |x, j| try t.expectEqual(3 * k + i + j * v.len, x);
    }
}
test "BatchedJoinBlockTests.TestPostThenReceive2" {
    try round(J, false);
}
test "BatchedJoinBlockTests.TestPostThenReceive3" {
    try round(J3, false);
}
test "BatchedJoinBlockTests.TestPostAllThenReceive" {
    try round(J, true);
    try round(J3, true);
}
fn unbalanced(comptime Block: type) !void {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try Block.init(&g, .{});
    inline for (&b.inputs, 0..) |*port, i| {
        for (1..4) |v| try port.post(@intCast(v));
        const tuple = b.output.tryReceive().?;
        inline for (tuple, 0..) |part, k| try t.expectEqualSlices(u32, if (i == k) &.{ 1, 2, 3 } else &.{}, part.slice());
    }
}
test "BatchedJoinBlockTests.TestUnbalanced2" {
    try unbalanced(J);
}
test "BatchedJoinBlockTests.TestUnbalanced3" {
    try unbalanced(J3);
}
test "BatchedJoinBlockTests.TestCompletion" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    inline for (.{ J, J3 }) |Block| {
        const b = try Block.init(&g, .{});
        inline for (&b.inputs) |*port| {
            try t.expect(b.node.active());
            port.complete();
        }
        try b.node.completion.waitTimeout(io, limit);
        try t.expect(b.output.tryReceive() == null);
    }
}
fn canceled(comptime Block: type) !void {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try Block.init(&g, .{ .initially_canceled = true });
    inline for (&b.inputs) |*port| {
        try t.expectError(error.Closed, port.post(1));
        try t.expectError(error.Closed, port.send(io, 1));
    }
    try t.expectError(error.Canceled, b.node.completion.waitTimeout(io, limit));
    try t.expect(b.output.tryReceive() == null);
}
test "BatchedJoinBlockTests.TestPrecanceled2" {
    try canceled(J);
}
test "BatchedJoinBlockTests.TestPrecanceled3" {
    try canceled(J3);
}
fn partial(targets: bool) !void {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    inline for (.{ J, J3 }, .{ 0, 2 }) |Block, k| {
        const b = try Block.init(&g, .{});
        try b.inputs[k].post(1);
        if (targets) {
            inline for (&b.inputs) |*p| p.complete();
        } else b.node.complete();
        try t.expectEqual(df.Status.completing, b.node.completion.status());
        const result = b.output.tryReceive().?;
        inline for (result, 0..) |part, i| try t.expectEqualSlices(u32, if (i == k) &.{1} else &.{}, part.slice());
        try b.node.completion.waitTimeout(io, limit);
    }
}
test "BatchedJoinBlockTests.TestCompletesThroughTargets" {
    try partial(true);
}
test "BatchedJoinBlockTests.TestCompletesThroughBlock" {
    try partial(false);
}
// DIFF: target fault propagated through a link instead of a separate target method.
test "BatchedJoinBlockTests.TestFaultsThroughTargets" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    inline for (.{ J, J3 }) |Block| {
        const src = try df.BufferBlock(u32).init(&g, .{});
        const b = try Block.init(&g, .{});
        try b.inputs[0].post(1);
        _ = try src.output.linkTo(&b.inputs[1], .{ .propagate_completion = true });
        src.node.fault(error.Format);
        try t.expectError(error.Faulted, b.node.completion.waitTimeout(io, limit));
        try t.expectEqual(error.Format, b.node.completion.cause().?);
        try t.expect(b.output.tryReceive() == null);
    }
}
test "BatchedJoinBlockTests.TestReserveReleaseConsume" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    inline for (.{ J, J3 }) |Block| {
        const b = try Block.init(&g, .{});
        for (1..4) |v| try b.inputs[1].post(@intCast(v));
        const r = b.output.reserve().?;
        try t.expect(b.output.tryReceive() == null);
        r.release();
        const current = b.output.reserve().?;
        try t.expectError(error.InvalidReservation, r.consume());
        const item = try current.consume();
        try t.expectEqualSlices(u32, &.{ 1, 2, 3 }, item[1].slice());
        try t.expect(b.output.tryReceive() == null);
    }
}
test "BatchedJoinBlockTests.TestConsumeToAccept" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const w = try df.WriteOnceBlock(u32).initClone(&g, .{}, struct {
        fn double(v: u32) u32 {
            return 2 * v;
        }
    }.double);
    try w.input.post(1);
    try w.node.completion.waitTimeout(io, limit);
    inline for (.{ One, One3 }, .{ 1, 2 }) |Block, k| {
        const b = try Block.init(&g, .{});
        _ = try w.output.linkTo(&b.inputs[k], .{ .propagate_completion = true });
        const result = b.output.tryReceive().?;
        inline for (result, 0..) |part, i| try t.expectEqualSlices(u32, if (i == k) &.{2} else &.{}, part.slice());
        inline for (&b.inputs, 0..) |*p, i| if (i != k) p.complete();
        try b.node.completion.waitTimeout(io, limit);
    }
}
fn offer(comptime Block: type) !void {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try Block.init(&g, .{});
    const src = try df.BufferBlock(u32).init(&g, .{});
    try b.inputs[0].post(1);
    _ = try src.output.linkTo(&b.inputs[0], .{});
    try src.input.post(2);
    for (1..3) |i| try t.expectEqual(i, b.output.tryReceive().?[0].items[0]);
}
// DIFF: typed direct and linked inputs, no message headers.
test "BatchedJoinBlockTests.TestOfferMessage2" {
    try offer(One);
}
// DIFF: typed direct and linked inputs, no message headers.
test "BatchedJoinBlockTests.TestOfferMessage3" {
    try offer(One3);
}
test "BatchedJoinBlockTests.TestMaxNumberOfGroups" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    inline for (.{ One, One3 }) |Block| {
        const b = try Block.init(&g, .{ .max_groups = 2 });
        try b.inputs[0].post(0);
        try b.inputs[0].post(1);
        inline for (&b.inputs) |*p| try t.expectError(error.Closed, p.post(42));
        for (0..2) |i| try t.expectEqual(i, b.output.tryReceive().?[0].items[0]);
        try b.node.completion.waitTimeout(io, limit);
    }
}
