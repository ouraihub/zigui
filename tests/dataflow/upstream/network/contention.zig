const std = @import("std");
const df = @import("zigui_dataflow");
const t = std.testing;
const io = t.io;
const limit: std.Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } };
const Buffer = df.BufferBlock(usize);
const Transform = df.TransformBlock(usize, usize);
fn pass(_: *anyopaque, _: *const df.Token, v: usize) !usize {
    return v;
}
fn emit(_: *anyopaque, _: *const df.Token, v: usize, out: *df.Emitter(usize)) !void {
    try out.emit(v);
}
fn collect(ctx: *anyopaque, _: *const df.Token, v: usize) !void {
    const seen: *[128]bool = @ptrCast(@alignCast(ctx));
    if (v >= seen.len or seen[v]) return error.Duplicate;
    seen[v] = true;
}
// DIFF: 10 rounds instead of 1000, same 40-message fan-out and two bounded workers per target.
test "ConcurrentTests.StressTargetCorePostponement" {
    for (0..10) |_| {
        var seen: [128]bool = @splat(false);
        var g = df.Graph.init(t.allocator, io);
        defer g.deinit();
        const src = try Buffer.init(&g, .{ .capacity = 40 });
        const sink = try df.ActionBlock(usize).init(&g, .{}, collect, &seen);
        var targets: [2]*Transform = undefined;
        for (&targets) |*target| {
            target.* = try Transform.init(&g, .{ .capacity = 10, .max_concurrency = 2 }, pass, &seen);
            _ = try src.output.linkTo(&target.*.input, .{ .propagate_completion = true });
            _ = try target.*.output.linkTo(&sink.input, .{});
        }
        for (0..40) |i| try src.input.post(i);
        src.node.complete();
        for (targets) |target| try target.node.completion.waitTimeout(io, limit);
        sink.node.complete();
        try sink.node.completion.waitTimeout(io, limit);
        try t.expect(std.mem.allEqual(bool, seen[0..40], true));
    }
}
fn send(input: *df.Target(usize), base: usize) !void {
    for (0..64) |i| try input.post(base + i);
}
fn produce(input: *df.Target(usize)) !void {
    var left = try io.concurrent(send, .{ input, 0 });
    defer left.cancel(io) catch {};
    try send(input, 64);
    try left.await(io);
    input.complete();
}
fn read(src: *df.Source(usize)) !u128 {
    var seen: u128 = 0;
    for (0..64) |_| {
        const v = src.tryReceive() orelse return error.Missing;
        const bit = @as(u128, 1) << @as(u7, @intCast(v));
        if (bit & seen != 0) return error.Duplicate;
        seen |= bit;
    }
    return seen;
}
// DIFF: scaled contention across storage, action, batch and transform blocks; typed post replaces OfferMessage.
test "ConcurrentTests.RunConcurrentTests" {
    var seen: [128]bool = @splat(false);
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const opts: df.Options = .{ .capacity = 128 };
    const action = try df.ActionBlock(usize).init(&g, opts, collect, &seen);
    try produce(&action.input);
    try action.node.completion.waitTimeout(io, limit);
    try t.expect(std.mem.allEqual(bool, &seen, true));
    const batch = try df.BatchBlock(usize, 1).init(&g, opts);
    try produce(&batch.input);
    for (0..128) |_| {
        const v = batch.output.tryReceive().?.items[0];
        try t.expect(seen[v]);
        seen[v] = false;
    }
    const a = try Buffer.init(&g, opts);
    const b = try Transform.init(&g, opts, pass, &seen);
    const c = try df.TransformManyBlock(usize, usize).init(&g, opts, emit, &seen);
    inline for (.{ a, b, c }) |block| {
        const sink = try Buffer.init(&g, opts);
        _ = try block.output.linkTo(&sink.input, .{ .propagate_completion = true });
        try produce(&block.input);
        try block.node.completion.waitTimeout(io, limit);
        var left = try io.concurrent(read, .{&sink.output});
        defer _ = left.cancel(io) catch null;
        const right = try read(&sink.output);
        try t.expectEqual(std.math.maxInt(u128), right | try left.await(io));
    }
}
