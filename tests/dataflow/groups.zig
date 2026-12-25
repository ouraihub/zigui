const std = @import("std");
const t = std.testing;
const io = t.io;
const df = @import("zigui_dataflow");
const Buffer = df.BufferBlock(u32);
const limit: std.Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } };

test "full batches and residual groups retain capacity until consumed" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const B = df.BatchBlock(u32, 2);
    try t.expectError(error.InvalidOptions, B.init(&g, .{ .capacity = 1 }));
    const b = try B.init(&g, .{ .capacity = 3 });
    try b.input.post(1);
    b.triggerBatch();
    try b.input.post(2);
    try b.input.post(3);
    try t.expectError(error.Full, b.input.post(4));
    const a = b.output.tryReceive().?;
    try b.input.post(4);
    b.node.complete();
    const full = b.output.tryReceive().?;
    const last = b.output.tryReceive().?;
    try t.expectEqualSlices(u32, &.{1}, a.slice());
    try t.expectEqualSlices(u32, &.{ 2, 3 }, full.slice());
    try t.expectEqualSlices(u32, &.{4}, last.slice());
    try b.node.completion.waitTimeout(io, limit);
    const discard = try B.init(&g, .{ .partial = .discard });
    try discard.input.post(5);
    discard.node.complete();
    try t.expect(discard.output.tryReceive() == null);
    try t.expectEqual(1, discard.node.metrics().dropped);
}

test "non-greedy batch takes distinct sources only when ready and honors trigger" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const a = try Buffer.init(&g, .{});
    const b = try Buffer.init(&g, .{});
    const group = try df.BatchBlock(u32, 2).init(&g, .{ .greedy = false });
    try t.expectError(error.Full, group.input.post(7));
    _ = try a.output.linkTo(&group.input, .{});
    _ = try b.output.linkTo(&group.input, .{});
    try a.input.post(1);
    try a.input.post(2);
    try t.expect(group.output.tryReceive() == null);
    try b.input.post(3);
    const full = group.output.tryReceive().?;
    try t.expectEqualSlices(u32, &.{ 1, 3 }, full.slice());
    group.triggerBatch();
    const tail = group.output.tryReceive().?;
    try t.expectEqualSlices(u32, &.{2}, tail.slice());
}

test "non-greedy join returns unmatched inputs to source and supports delayed send" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const src = try Buffer.init(&g, .{});
    const join = try df.JoinBlock(u32, u16).init(&g, .{ .greedy = false });
    _ = try src.output.linkTo(&join.inputs[0], .{});
    try src.input.post(7);
    try t.expectEqual(7, src.output.tryReceive().?);
    try src.input.post(8);
    try join.inputs[1].sendTimeout(io, 21, limit);
    const pair = join.output.tryReceive().?;
    try t.expectEqual(8, pair[0]);
    try t.expectEqual(21, pair[1]);
    try src.input.post(9);
    join.inputs[1].complete();
    try join.node.completion.waitTimeout(io, limit);
    try t.expectEqual(9, src.output.tryReceive().?);
}

test "postponed send cancellation removes exactly its own record" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const j = try df.JoinBlock(u32, u32).init(&g, .{ .greedy = false });
    const now: std.Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(0) } };
    try t.expectError(error.Timeout, j.inputs[0].sendTimeout(io, 1, now));
    var first = try io.concurrent(df.Target(u32).sendTimeout, .{ &j.inputs[0], io, 2, limit });
    const second = j.inputs[1].sendTimeout(io, 3, limit);
    try first.await(io);
    try second;
    try t.expectEqual(2, j.output.tryReceive().?[0]);
}

test "greedy join waits for partners of a completed input; three ports keep their types" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const j = try df.JoinBlock3(u32, i16, bool).init(&g, .{ .capacity = 1 });
    try j.inputs[0].post(4);
    j.inputs[0].complete();
    try j.inputs[1].post(-6);
    try t.expectError(error.Full, j.inputs[1].post(5));
    try j.inputs[2].post(true);
    try t.expectError(error.Closed, j.inputs[2].post(false));
    const v = j.output.tryReceive().?;
    try t.expect(v[0] == 4 and v[1] == -6 and v[2]);
    try j.node.completion.waitTimeout(io, limit);
}

test "batched join counts combined arrivals, not pairs, and drains tail after all close" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const j = try df.BatchedJoinBlock(u8, i32, 3).init(&g, .{});
    try j.inputs[0].post(4);
    try j.inputs[1].post(-1);
    try j.inputs[0].post(6);
    j.inputs[0].complete();
    try j.inputs[1].post(-2);
    j.inputs[1].complete();
    const first = j.output.tryReceive().?;
    const second = j.output.tryReceive().?;
    try t.expectEqualSlices(u8, &.{ 4, 6 }, first[0].slice());
    try t.expectEqualSlices(i32, &.{-1}, first[1].slice());
    try t.expectEqual(0, second[0].len);
    try t.expectEqualSlices(i32, &.{-2}, second[1].slice());
    try j.node.completion.waitTimeout(io, limit);
    const three = try df.BatchedJoinBlock3(u8, u16, u32, 2).init(&g, .{ .max_groups = 1 });
    try three.inputs[2].post(42);
    try three.inputs[1].post(5);
    try t.expectError(error.Closed, three.inputs[0].post(9));
    try t.expectEqual(42, three.output.tryReceive().?[2].items[0]);
}
