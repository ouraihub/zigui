const df = @import("zigui_dataflow");
const std = @import("std");
const t = std.testing;

fn action(_: *anyopaque, _: *const df.Token, _: u8) !void {}
fn transform(_: *anyopaque, _: *const df.Token, v: u8) !u8 {
    return v;
}
fn expand(_: *anyopaque, _: *const df.Token, v: u8, sink: *df.Emitter(u8)) anyerror!void {
    try sink.emit(v);
}
fn stream(ctx: *anyopaque, token: *const df.Token, v: u8, sink: *df.Emitter(u8)) std.Io.ConcurrentError!df.TransformManyBlock(u8, u8).Future {
    return t.io.concurrent(expand, .{ ctx, token, v, sink });
}
fn check(comptime Block: type, comptime expected: []const u8, comptime callback: anytype) !void {
    var g = df.Graph.init(t.allocator, t.io);
    defer g.deinit();
    const cases = [_][]const u8{ "{0} Id={1}", "none", "foo {0}", "foo {0} bar {1}" };
    const results = [_][]const u8{ expected ++ " Id=1", "none", "foo " ++ expected, "foo " ++ expected ++ " bar 4" };
    for (cases, results, 0..) |fmt, result, index| {
        const opts: df.Options = if (index == 0) .{} else .{ .name_format = fmt };
        const b = if (@TypeOf(callback) == @TypeOf(null))
            try Block.init(&g, opts)
        else if (@TypeOf(callback) == @TypeOf(stream))
            try Block.initAsync(&g, opts, callback, &g)
        else
            try Block.init(&g, opts, callback, &g);
        var buf: [80]u8 = undefined;
        try t.expectEqualStrings(result, try b.node.describe(&buf));
        try t.expectError(error.NoSpaceLeft, b.node.describe(buf[0..1]));
        b.node.complete();
        try t.expectEqualStrings(result, try b.node.describe(&buf));
    }
}
test "ActionBlockTests.TestToString" {
    try check(df.ActionBlock(u8), "ActionBlock", action);
}
test "TransformBlockTests.TestToString" {
    try check(df.TransformBlock(u8, u8), "TransformBlock", transform);
}
test "TransformManyBlockTests.TestToString" {
    try check(df.TransformManyBlock(u8, u8), "TransformManyBlock", expand);
}
test "TransformManyBlockTests.TestToStringAsyncEnumerable" {
    try check(df.TransformManyBlock(u8, u8), "TransformManyBlock", stream);
}
test "BufferBlockTests.TestToString" {
    try check(df.BufferBlock(u8), "BufferBlock", null);
}
test "BroadcastBlockTests.TestToString" {
    try check(df.BroadcastBlock(u8), "BroadcastBlock", null);
}
test "WriteOnceBlockTests.TestToString" {
    try check(df.WriteOnceBlock(u8), "WriteOnceBlock", null);
}
test "JoinBlockTests.TestToString" {
    try check(df.JoinBlock(u8, u8), "JoinBlock", null);
}
test "BatchedJoinBlockTests.TestToString" {
    try check(df.BatchedJoinBlock(u8, u8, 3), "BatchedJoinBlock", null);
}
test "BatchBlockTests.TestToString" {
    try check(df.BatchBlock(u8, 2), "BatchBlock", null);
}
