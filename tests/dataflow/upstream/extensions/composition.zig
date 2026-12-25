const std = @import("std");
const df = @import("zigui_dataflow");
const t = std.testing;
const io = t.io;
const Buffer = df.BufferBlock(u32);
const limit: std.Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } };
const Ports = struct {
    input: *df.Target(u32),
    output: *df.Source(u32),
    fn forward(ctx: *anyopaque, _: *const df.Token, v: u32) !void {
        const sink: *Buffer = @ptrCast(@alignCast(ctx));
        try sink.input.post(v);
    }
    fn init(g: *df.Graph, b: *Buffer) !Ports {
        const a = try df.ActionBlock(u32).init(g, .{}, forward, b);
        return .{ .input = &a.input, .output = &b.output };
    }
    fn drain(p: Ports) !void {
        p.input.complete();
        try p.input.node.completion.waitTimeout(io, limit);
    }
};
// DIFF: consumer pairs borrowed endpoints rather than allocating an Encapsulate wrapper.
test "DataflowBlockExtensionsTests.TestEncapsulate_LinkingAndUnlinking" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const p = try Ports.init(&g, try Buffer.init(&g, .{}));
    const target = try Buffer.init(&g, .{});
    const one = try p.output.linkTo(&target.input, .{});
    const two = try p.output.linkTo(&target.input, .{});
    try p.input.post(1);
    try t.expectEqual(1, try target.output.receive(io));
    one.unlink();
    try p.input.post(2);
    try t.expectEqual(2, try target.output.receive(io));
    two.unlink();
    try p.input.post(3);
    try p.drain();
    try t.expectEqual(3, p.output.tryReceive().?);
    try t.expect(target.output.tryReceive() == null);
}
// DIFF: explicit link propagation instead of a continuation on the wrapper.
test "DataflowBlockExtensionsTests.TestEncapsulate_EncapsulateBoundedTarget" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    var count: usize = 0;
    const tr = try df.TransformBlock(u32, u32).init(&g, .{ .capacity = 1 }, struct {
        fn run(ctx: *anyopaque, _: *const df.Token, v: u32) !u32 {
            const n: *usize = @ptrCast(@alignCast(ctx));
            n.* += 1;
            return v;
        }
    }.run, &count);
    const src = try Buffer.init(&g, .{});
    const buf = try Buffer.init(&g, .{});
    const sink = try Buffer.init(&g, .{});
    const ports = try df.Propagator(u32, u32).init(&tr.input, &buf.output);
    _ = try src.output.linkTo(ports.input, .{ .propagate_completion = true });
    _ = try tr.output.linkTo(&buf.input, .{ .propagate_completion = true });
    _ = try ports.output.linkTo(&sink.input, .{ .propagate_completion = true });
    for (0..10) |i| try src.input.post(@intCast(i));
    src.node.complete();
    try ports.output.node.completion.waitTimeout(io, limit);
    try t.expectEqual(10, count);
    for (0..10) |i| try t.expectEqual(i, sink.output.tryReceive().?);
}
// DIFF: input and output completion are explicitly sequenced by the owner.
test "DataflowBlockExtensionsTests.TestEncapsulate_ReserveAndRelease" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const left = try Ports.init(&g, try Buffer.init(&g, .{}));
    const right = try Ports.init(&g, try Buffer.init(&g, .{}));
    const join = try df.JoinBlock(u32, u32).init(&g, .{ .greedy = false });
    _ = try left.output.linkTo(&join.inputs[0], .{ .propagate_completion = true });
    _ = try right.output.linkTo(&join.inputs[1], .{ .propagate_completion = true });
    for (0..2) |_| {
        try left.input.post(1);
        try right.input.post(2);
        const pair = try join.output.receive(io);
        try t.expectEqual(1, pair[0]);
        try t.expectEqual(2, pair[1]);
    }
    try left.drain();
    try right.drain();
    left.output.node.complete();
    right.output.node.complete();
    try join.node.completion.waitTimeout(io, limit);
}
// DIFF: explicit head reservation substitutes for TryReceive(predicate).
test "DataflowBlockExtensionsTests.TestEncapsulate_Receives" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try Buffer.init(&g, .{});
    for ([_]u32{ 1, 4 }) |base| {
        const p = try Ports.init(&g, b);
        for (0..3) |i| try p.input.post(base + @as(u32, @intCast(i)));
        try p.drain();
        const head = p.output.reserve().?;
        try t.expectEqual(base, head.value);
        head.release();
        for (0..3) |i| try t.expectEqual(base + i, p.output.tryReceive().?);
        try t.expect(p.output.tryReceive() == null);
    }
}
// DIFF: stop the input node, independent of the paired source.
test "DataflowBlockExtensionsTests.TestEncapsulate_CompleteAndFaultPassthrough" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try Buffer.init(&g, .{});
    const first = try Ports.init(&g, b);
    const p = try df.Propagator(u32, u32).init(first.input, first.output);
    p.complete();
    try first.input.node.completion.waitTimeout(io, limit);
    try t.expect(!p.completion.finished());
    const second = try Ports.init(&g, b);
    const q = try df.Propagator(u32, u32).init(second.input, second.output);
    q.fault(error.Format);
    try t.expectError(error.Faulted, second.input.node.completion.waitTimeout(io, limit));
    try t.expectEqual(error.Format, second.input.node.completion.cause().?);
    try t.expect(b.node.active());
}
