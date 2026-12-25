const std = @import("std");
const df = @import("zigui_dataflow");
const h = @import("common.zig");
const t = std.testing;
const io = t.io;
const Once = df.WriteOnceBlock(i32);
const Broadcast = df.BroadcastBlock(i32);
const Buffer = df.BufferBlock(i32);

fn increment(x: i32) i32 {
    return x + 1;
}

fn pass(_: *anyopaque, _: *const df.Token, x: i32) anyerror!i32 {
    return x;
}

pub fn broadcasting(comptime Block: type) !void {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const block = try Block.initClone(&g, .{}, increment);
    var targets: [3]*df.TransformBlock(i32, i32) = undefined;
    var results: [3]*Buffer = undefined;
    for (&targets, &results) |*target, *result| {
        target.* = try df.TransformBlock(i32, i32).init(&g, .{}, pass, &g);
        result.* = try Buffer.init(&g, .{});
        _ = try block.output.linkTo(&target.*.input, .{});
        _ = try target.*.output.linkTo(&result.*.input, .{});
    }
    const values: []const i32 = if (Block == Once) &.{42} else &.{ 0, 1, 2 };
    for (values) |value| try block.input.post(value);
    for (targets) |target| {
        target.node.complete();
        try target.node.completion.waitTimeout(io, h.limit);
    }
    for (values) |value| {
        for (results) |result| try t.expectEqual(value + 1, result.output.tryReceive().?);
    }
    for (results) |result| try t.expect(result.output.tryReceive() == null);
}

pub fn receiveThenPost(comptime Block: type) !void {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    for (h.flags) |wait| {
        const block = try Block.init(&g, .{});
        try h.receiveThenPost(i32, block, if (wait) 16 else 42, wait);
        if (Block == Once) try block.node.completion.waitTimeout(io, h.limit);
    }
}

fn negate(x: i32) i32 {
    return -x;
}

pub fn cloning(comptime Block: type) !void {
    try checkClone(i32, Block, negate, 42, 43, -42);
    var first: u8 = 1;
    var other: u8 = 2;
    const Pointers = if (Block == Once) df.WriteOnceBlock(*u8) else df.BroadcastBlock(*u8);
    try checkClone(*u8, Pointers, null, &first, &other, &first);
}

fn checkClone(comptime T: type, comptime Block: type, clone: ?*const fn (T) T, value: T, other: T, expected: T) !void {
    const Result = struct {
        seen: ?T = null,
        fn record(ctx: *anyopaque, _: *const df.Token, item: T) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.seen != null) return error.Duplicate;
            self.seen = item;
        }
    };
    var result: Result = .{};
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const block = try Block.initClone(&g, .{}, clone);
    try block.input.post(value);
    if (Block == df.WriteOnceBlock(T)) try t.expectError(error.Closed, block.input.post(other));
    for (0..3) |_| {
        try t.expectEqual(expected, block.output.tryReceive().?);
        var items: [2]T = undefined;
        const batch = block.output.tryReceiveAll(&items);
        try t.expectEqual(1, batch.len);
        try t.expectEqual(expected, batch[0]);
        try t.expectEqual(expected, try block.output.receive(io));
        var future = try io.concurrent(df.Source(T).receive, .{ &block.output, io });
        try t.expectEqual(expected, try future.await(io));
        try t.expectEqual(1, block.node.metrics().queued);
    }
    const target = try df.ActionBlock(T).init(&g, .{}, Result.record, &result);
    _ = try block.output.linkTo(&target.input, .{ .propagate_completion = true });
    if (Block == df.BroadcastBlock(T)) block.node.complete();
    try target.node.completion.waitTimeout(io, h.limit);
    try t.expectEqual(expected, result.seen.?);
}

pub fn reserve(comptime Block: type) !void {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    for ([_]i32{ 1, 2 }) |value| {
        const block = try Block.initClone(&g, .{}, h.twice);
        const full = try Buffer.init(&g, .{ .capacity = 1 });
        try full.input.post(99);
        try block.input.post(value);
        _ = try block.output.linkTo(&full.input, .{});
        const held = block.output.reserve().?;
        if (value == 1) held.release() else try t.expectEqual(value * 2, try held.consume());
        try t.expectEqual(value * 2, block.output.tryReceive().?);
        try t.expectEqual(99, full.output.tryReceive().?);
        // A completed write-once source detaches a declining subscriber.
        if (Block == Broadcast) {
            try t.expectEqual(value * 2, full.output.tryReceive().?);
        } else try t.expect(full.output.tryReceive() == null);
        try t.expectEqual(value * 2, block.output.tryReceive().?);
    }
}
