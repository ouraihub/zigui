const std = @import("std");
const math = @import("zigui_math");

pub fn measure(_: ?*anyopaque, _: u21, style: math.Style) math.Metrics {
    const em: f32 = if (style.level == 0) 20 else 12;
    return .{ .width = em / 2, .ascent = em * 0.75, .descent = em * 0.25, .em = em };
}

pub fn main() !void {
    var result: math.Layout = .{};
    try math.layout(&result, "\\frac{x}{y}", measure, null);
    var top: ?f32 = null;
    var bottom: ?f32 = null;
    var bar: ?f32 = null;
    for (result.operations()) |op| switch (op) {
        .glyph => |g| switch (g.codepoint) {
            'x' => top = g.baseline,
            'y' => bottom = g.baseline,
            else => return error.UnexpectedGlyph,
        },
        .stroke => |s| bar = s.y1,
    };
    const y = bar orelse return error.MissingBar;
    if ((top orelse return error.MissingNumerator) >= y or
        (bottom orelse return error.MissingDenominator) <= y) return error.OverlappingFraction;
    std.debug.print("fraction {d} x {d}, bar y={d}\n", .{ result.box.width, result.height, y });

    if (math.layout(&result, "x^", measure, null)) {
        return error.AcceptedBrokenScript;
    } else |err| if (err != error.Invalid) return err;
    if (result.operations().len != 0 or result.height != 0) return error.StaleFormula;
}
