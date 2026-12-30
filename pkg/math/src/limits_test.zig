const std = @import("std");
const math = @import("root.zig");
const t = std.testing;

fn measure(_: ?*anyopaque, _: u21, _: math.Style) math.Metrics {
    return .{ .width = 8, .ascent = 12, .descent = 4, .em = 16 };
}

fn expectBoundary(valid: []const u8, overflow: []const u8, failure: math.Error) !void {
    var result: math.Layout = .{};
    try math.layout(&result, valid, measure, null);
    try t.expect(result.operations().len > 0);
    try t.expectError(failure, math.layout(&result, overflow, measure, null));
    try t.expectEqual(0, result.operations().len);
    try t.expectEqual(math.Box{}, result.box);
    try t.expectEqual(0, result.baseline);
    try t.expectEqual(0, result.height);
    try math.layout(&result, "x", measure, null);
    try t.expectEqual(8, result.box.width);
    try t.expectEqual(16, result.height);
}

test "source limit counts UTF-8 bytes independently of emitted operations" {
    // Empty groups consume bytes without spending glyph operations.
    var source: [math.max_source_bytes + 1]u8 = undefined;
    const end = math.max_source_bytes - 4;
    for (source[0..end], 0..) |*c, i| c.* = "{}"[i % 2];
    @memcpy(source[end..], "中xx");
    try expectBoundary(source[0 .. end + 3], &source, error.TooLong);
    try expectBoundary(source[0..math.max_source_bytes], &source, error.TooLong);
}

test "nested group limit is inclusive" {
    const center = math.max_depth + 1;
    var source: [2 * center + 1]u8 = undefined;
    @memset(source[0..center], '{');
    source[center] = 'x';
    @memset(source[center + 1 ..], '}');
    try expectBoundary(source[2 .. source.len - 2], &source, error.TooDeep);
    try expectBoundary(source[1 .. source.len - 1], &source, error.TooDeep);
}

test "operation limit counts fraction strokes as well as glyphs" {
    const fraction = "\\frac{x}{y}";
    var source: [fraction.len + math.max_ops - 2]u8 = @splat('x');
    @memcpy(source[0..fraction.len], fraction);
    try expectBoundary(source[0 .. source.len - 2], &source, error.TooManyOps);
    try expectBoundary(source[0 .. source.len - 1], &source, error.TooManyOps);
}
