//! Standalone consumer: exercise only the public module, never private queues.
const std = @import("std");
const df = @import("zigui_dataflow");
const t = std.testing;
const io = t.io;
const Buffer = df.BufferBlock(u32);
const limit: std.Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } };

test {
    _ = @import("execution.zig");
    _ = @import("concurrency.zig");
    _ = @import("groups.zig");
    _ = @import("device.zig");
    _ = @import("stability.zig");
    _ = @import("pipelines.zig");
}

test "buffer retains unlinked FIFO through completion and rejects new messages" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try Buffer.init(&g, .{ .capacity = 2 });
    try b.input.post(11);
    try b.input.post(22);
    try t.expectError(error.Full, b.input.post(33));
    b.node.complete();
    try t.expectEqual(df.Status.completing, b.node.completion.status());
    try t.expectError(error.Closed, b.input.post(44));
    try t.expectEqual(11, b.output.tryReceive().?);
    try t.expectEqual(22, try b.output.receive(io));
    try t.expectError(error.Closed, b.output.receive(io));
    try b.node.completion.waitTimeout(io, limit);
    b.node.cancel();
    b.node.fault(error.Late);
    try b.node.completion.wait(io);
}

test "blocked sender resumes once, cancellation and timeout leave no ghost item" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try Buffer.init(&g, .{ .capacity = 1 });
    try b.input.post(10);
    const instant: std.Io.Timeout = .{
        .duration = .{ .clock = .awake, .raw = .fromMilliseconds(0) },
    };
    try t.expectError(error.Timeout, b.input.sendTimeout(io, 11, instant));
    var canceled = try io.concurrent(df.Target(u32).send, .{ &b.input, io, 12 });
    try t.expectError(error.Canceled, canceled.cancel(io));
    var resumed = try io.concurrent(df.Target(u32).sendTimeout, .{ &b.input, io, 13, limit });
    const before = b.output.tryReceive();
    try resumed.await(io);
    try t.expectEqual(10, before.?);
    var closed = try io.concurrent(df.Target(u32).sendTimeout, .{ &b.input, io, 14, limit });
    b.node.complete();
    try t.expectError(error.Closed, closed.await(io));
    try t.expectEqual(13, b.output.tryReceive().?);
    try t.expect(b.output.tryReceive() == null);
}

fn even(v: u32) bool {
    return v % 2 == 0;
}

test "dynamic links retain declined heads, prefer matching targets and honor quota" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const src = try Buffer.init(&g, .{});
    const dst = try Buffer.init(&g, .{ .capacity = 1 });
    const fallback = try Buffer.init(&g, .{});
    try dst.input.post(9);
    const link = try src.output.linkTo(&dst.input, .{ .filter = even, .max_messages = 1 });
    try src.input.post(2);
    try src.input.post(3);
    try t.expectEqual(9, dst.output.tryReceive().?);
    try t.expectEqual(2, dst.output.tryReceive().?);
    try src.input.post(4);
    link.unlink();
    const other = try src.output.linkTo(&fallback.input, .{});
    try t.expectEqual(3, fallback.output.tryReceive().?);
    try t.expectEqual(4, fallback.output.tryReceive().?);
    try t.expectError(error.Cycle, fallback.output.linkTo(&src.input, .{}));
    other.unlink();
    other.unlink();
    try src.input.post(5);
    try t.expectEqual(5, src.output.tryReceive().?);
    try t.expect(fallback.output.tryReceive() == null);
}

test "full or closed target permits a fallback, filters never consume a rejected head" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const src = try Buffer.init(&g, .{});
    const dst = try Buffer.init(&g, .{ .capacity = 1 });
    _ = try src.output.linkTo(&dst.input, .{ .filter = even });
    try src.input.post(1);
    try src.input.post(2);
    try t.expect(dst.output.tryReceive() == null);
    const sink = try df.NullTarget(u32).init(&g);
    _ = try src.output.linkTo(&sink.input, .{});
    try src.input.post(4);
    try t.expectEqual(2, dst.output.tryReceive().?);
    dst.node.complete();
    try src.input.post(6);
    try t.expectEqual(3, sink.node.metrics().dropped);
}

test "late subscription, propagation opt-in and source cancellation" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const src = try Buffer.init(&g, .{});
    const dst = try Buffer.init(&g, .{});
    _ = try src.output.linkTo(&dst.input, .{});
    src.node.fault(error.Device);
    try dst.input.post(7);
    const late = try Buffer.init(&g, .{});
    _ = try src.output.linkTo(&late.input, .{ .propagate_completion = true });
    try t.expectError(error.Faulted, late.node.completion.waitTimeout(io, limit));
    try t.expectEqual(error.Device, late.node.completion.cause().?);
    const preview = try Buffer.init(&g, .{});
    _ = try preview.output.linkTo(&dst.input, .{ .propagate_completion = true });
    preview.node.cancel();
    try t.expectEqual(7, dst.output.tryReceive().?);
    try dst.node.completion.waitTimeout(io, limit);
    try t.expectError(error.Canceled, preview.node.completion.wait(io));
}

test "reservation pins the head, release retries links, choose consumes exactly one" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const a = try Buffer.init(&g, .{});
    const b = try Buffer.init(&g, .{});
    try a.input.post(8);
    try b.input.post(9);
    const r = a.output.reserve().?;
    const pick = try df.Source(u32).choose(io, &.{ &a.output, &b.output });
    try t.expectEqual(1, pick.index);
    try t.expectEqual(9, pick.value);
    _ = try a.output.linkTo(&b.input, .{});
    try t.expect(b.output.tryReceive() == null);
    r.release();
    try t.expectError(error.InvalidReservation, r.consume());
    const next = b.output.reserve().?;
    try t.expectEqual(8, try next.consume());
    try t.expectError(error.InvalidReservation, next.consume());
}

test "broadcast delivers to both, slow consumer catches latest, once replays to late links" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try df.BroadcastBlock(u32).init(&g, .{});
    const fast = try Buffer.init(&g, .{});
    const slow = try Buffer.init(&g, .{ .capacity = 1 });
    _ = try b.output.linkTo(&fast.input, .{});
    const link = try b.output.linkTo(&slow.input, .{});
    for (1..4) |i| try b.input.post(@intCast(i));
    try t.expectEqual(1, slow.output.tryReceive().?);
    try t.expectEqual(3, slow.output.tryReceive().?);
    link.unlink();
    for (1..4) |i| try t.expectEqual(i, fast.output.tryReceive().?);
    try t.expectEqual(3, b.output.tryReceive().?);
    try t.expectEqual(3, b.output.tryReceive().?);
    const once = try df.WriteOnceBlock(u32).initClone(&g, .{}, struct {
        fn copy(v: u32) u32 {
            return v + 1;
        }
    }.copy);
    try once.input.post(20);
    try t.expectError(error.Closed, once.input.post(21));
    _ = try once.output.linkTo(&slow.input, .{});
    try t.expectEqual(21, slow.output.tryReceive().?);
    try t.expectEqual(21, once.output.tryReceive().?);
}
