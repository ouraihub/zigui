const std = @import("std");
const df = @import("zigui_dataflow");
const t = std.testing;
const io = t.io;
const limit: std.Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } };
fn accept(_: *anyopaque, _: *const df.Token, _: u32) !void {}

// DIFF: usize excludes negative values; validation at init instead of mutable property setters.
test "DataflowBlockOptionsTests.TestInvalidArguments" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    var ctx: u8 = 0;
    try t.expectError(error.InvalidOptions, df.BufferBlock(u32).init(&g, .{ .capacity = 0 }));
    try t.expectError(error.InvalidOptions, df.ActionBlock(u32).init(&g, .{ .max_concurrency = 0 }, accept, &ctx));
    try t.expectError(error.InvalidOptions, df.BatchBlock(u32, 2).init(&g, .{ .max_groups = 0 }));
}
// DIFF: Zig defaults to 16 values, not the upstream Unbounded setting.
test "DataflowBlockOptionsTests.TestDefaultValues" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try df.BufferBlock(u32).init(&g, .{});
    for (0..16) |v| try b.input.post(@intCast(v));
    try t.expectError(error.Full, b.input.post(16));
    try t.expectEqual(0, b.output.tryReceive().?);
    try b.input.post(16);
    for (1..17) |v| try t.expectEqual(v, b.output.tryReceive().?);
}
// DIFF: options are copied at init; verify their observable effect rather than getter/setter identity.
test "DataflowBlockOptionsTests.TestPropertyRoundtripping" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    var opts: df.Options = .{ .capacity = 2, .max_groups = 2 };
    const b = try df.BatchBlock(u32, 1).init(&g, opts);
    opts.greedy = false;
    opts.max_groups = 1;
    const c = try df.BatchBlock(u32, 1).init(&g, opts);
    try b.input.post(1);
    try b.input.post(2);
    try t.expectError(error.Closed, b.input.post(3));
    try t.expectError(error.Full, c.input.post(1));
    try c.input.sendTimeout(io, 2, limit);
    try t.expectError(error.Closed, c.input.send(io, 3));
    try t.expectEqual(2, c.output.tryReceive().?.items[0]);
}
// DIFF: stable native diagnostic snapshots rather than CLR DebuggerTypeProxy metadata.
test "DebugAttributeTests.TestDebuggerDisplaysAndTypeProxies" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try df.BufferBlock(u8).init(&g, .{ .name_format = "{{{0}}}:{1}" });
    var buf: [64]u8 = undefined;
    try t.expectEqualStrings("{BufferBlock}:1", try b.node.describe(&buf));
    try b.input.post(8);
    b.node.complete();
    const held = b.node.snapshot();
    try t.expectEqual(df.Status.completing, held.status);
    try t.expectEqual(1, held.metrics.queued);
    try t.expectEqual(8, b.output.tryReceive().?);
    const drained = b.node.snapshot();
    try t.expectEqual(held.id, drained.id);
    try t.expectEqual(0, drained.metrics.queued);
    try t.expectEqual(df.Status.completed, drained.status);
}

// DIFF: graph-local trace instead of Windows ETW.
test "EtwTests.TestEtw" {
    const Log = struct {
        const Entry = struct { id: usize, kind: df.Trace.Event };
        entries: [9]Entry = undefined,
        len: usize = 0,
        fn record(ctx: *anyopaque, id: usize, kind: df.Trace.Event) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.entries[self.len] = .{ .id = id, .kind = kind };
            self.len += 1;
        }
    };
    var log: Log = .{};
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    g.trace = .{ .context = &log, .record = Log.record };
    const a = try df.ActionBlock(u32).init(&g, .{}, accept, &log);
    const b = try df.BufferBlock(u32).init(&g, .{});
    const link = try b.output.linkTo(&a.input, .{});
    link.unlink();
    try a.input.post(42);
    a.node.complete();
    try a.node.completion.waitTimeout(io, limit);
    b.node.complete();
    try b.node.completion.waitTimeout(io, limit);
    try t.expectEqual(9, log.len);
    for ([_]df.Trace.Event{ .created, .created, .linked, .unlinked, .accepted, .started, .returned, .completed, .completed }, 0..) |event, i| {
        try t.expectEqual(event, log.entries[i].kind);
        try t.expectEqual(if ((i >= 1 and i <= 3) or i == 8) b.node.id else a.node.id, log.entries[i].id);
    }
}
