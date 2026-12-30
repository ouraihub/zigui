//! Bounded, UI-independent math parsing and layout.
//! Source and original tests: zig-kit/src/math at 37c1dfe9a1348b93548a8e25d6d13bbe21888688.
const std = @import("std");
const symbols = @import("symbols.zig");

pub const max_source_bytes = 4096;
pub const max_depth = 32;
pub const max_ops = 1024;
pub const Error = error{ Invalid, UnsupportedCommand, TooLong, TooDeep, TooManyOps, InvalidMetrics };
pub const Font = enum { upright, italic, bold, blackboard, calligraphic, mono };
pub const Color = enum { default, red, blue, green };
pub const Style = struct { level: u8 = 0, font: Font = .italic, color: Color = .default };
pub const Metrics = struct { width: f32, ascent: f32, descent: f32, em: f32 };
pub const Measure = *const fn (context: ?*anyopaque, codepoint: u21, style: Style) Metrics;
pub const Op = union(enum) {
    glyph: struct { codepoint: u21, style: Style, x: f32, baseline: f32 },
    stroke: struct { x1: f32, y1: f32, x2: f32, y2: f32, width: f32 },
};
pub const Box = struct { width: f32 = 0, up: f32 = 0, down: f32 = 0, first: u16 = 0, last: u16 = 0 };
pub const Layout = struct {
    ops: [max_ops]Op = undefined,
    count: u16 = 0,
    box: Box = .{},
    baseline: f32 = 0,
    height: f32 = 0,
    pub fn operations(result: *const Layout) []const Op {
        return result.ops[0..result.count];
    }
};

pub fn symbol(name: []const u8) ?u21 {
    return symbols.get(name);
}

/// The callback must return consistent metrics for the duration of the call.
/// The caller owns the result. Errors invalidate previous geometry and clear operations.
pub fn layout(output: *Layout, source: []const u8, measure: Measure, context: ?*anyopaque) Error!void {
    output.count = 0;
    output.box = .{};
    output.baseline = 0;
    output.height = 0;
    layoutInner(output, source, measure, context) catch |err| {
        output.count = 0;
        output.box = .{};
        output.baseline = 0;
        output.height = 0;
        return err;
    };
}

fn layoutInner(output: *Layout, source: []const u8, measure: Measure, context: ?*anyopaque) Error!void {
    if (source.len > max_source_bytes) return error.TooLong;
    output.* = try @import("parser.zig").parse(source, measure, context);
    var top: f32 = 0;
    var bottom: f32 = 0;
    var right: f32 = 0;
    for (output.operations()) |op| switch (op) {
        .glyph => |glyph| {
            const metrics = measure(context, glyph.codepoint, glyph.style);
            top = @min(top, glyph.baseline - metrics.ascent);
            bottom = @max(bottom, glyph.baseline + metrics.descent);
            right = @max(right, glyph.x + metrics.width);
        },
        .stroke => |stroke| {
            top = @min(top, @min(stroke.y1, stroke.y2) - stroke.width / 2);
            bottom = @max(bottom, @max(stroke.y1, stroke.y2) + stroke.width / 2);
            right = @max(right, @max(stroke.x1, stroke.x2) + stroke.width / 2);
        },
    };
    for (0..output.count) |i| {
        switch (output.ops[i]) {
            .glyph => output.ops[i].glyph.baseline -= top,
            .stroke => {
                output.ops[i].stroke.y1 -= top;
                output.ops[i].stroke.y2 -= top;
            },
        }
    }
    output.box.up = -top;
    output.box.down = bottom - top;
    output.box.width = right;
    output.baseline = -top;
    output.height = bottom - top;
}

test {
    _ = @import("limits_test.zig");
}

test "scripts clear following punctuation on glyphs, operators and compound atoms" {
    const Test = struct {
        fn measure(_: ?*anyopaque, cp: u21, style: Style) Metrics {
            const em: f32 = if (style.level == 0) 20 else 14.6;
            return .{
                .width = if (cp == 0) 0 else em / 2,
                .ascent = em * 0.78,
                .descent = em * 0.22,
                .em = em,
            };
        }
        fn glyph(result: *const Layout, cp: u21) !@FieldType(Op, "glyph") {
            for (result.operations()) |op| {
                if (op == .glyph and op.glyph.codepoint == cp) return op.glyph;
            }
            return error.GlyphNotFound;
        }
    };
    var result: Layout = .{};
    for ([_][]const u8{
        "B_{kj},C", "x^2_j,C",          "x_j^2,C",       "\\sum_j^2,C", "\\int_j^2,C",
        "{AB}_j,C", "\\frac{a}{b}_j,C", "\\sqrt{x}_j,C",
    }) |source| {
        try layout(&result, source, Test.measure, null);
        const j = try Test.glyph(&result, 'j');
        const comma = try Test.glyph(&result, ',');
        const next = try Test.glyph(&result, 'C');
        const metrics = Test.measure(null, 'j', j.style);
        try std.testing.expectApproxEqAbs(next.baseline, comma.baseline, 0.001);
        try std.testing.expect(j.baseline - comma.baseline >= 3.9);
        try std.testing.expect(j.baseline - comma.baseline <= 4.1);
        try std.testing.expect(comma.x - (j.x + metrics.width) > 1);
        if (std.mem.indexOfScalar(u8, source, '2') != null) {
            const upper = try Test.glyph(&result, '2');
            try std.testing.expect(j.baseline - metrics.ascent > upper.baseline + metrics.descent);
        }
    }
}

test "math layout emits positioned glyph and strokes for common formulas" {
    const Test = struct {
        fn measure(_: ?*anyopaque, cp: u21, style: Style) Metrics {
            const em: f32 = 20 / @as(f32, @floatFromInt(style.level + 1));
            return .{ .width = if (cp == 0) 0 else em * 0.55, .ascent = em * 0.75, .descent = em * 0.25, .em = em };
        }
    };
    var reference: Layout = .{};
    try layout(&reference, "E = mc^2", Test.measure, null);
    try std.testing.expect(reference.box.width > 0);
    var saw_sup = false;
    for (reference.operations()) |op| switch (op) {
        .glyph => |glyph| if (glyph.codepoint == '2') {
            saw_sup = true;
        },
        .stroke => {},
    };
    try std.testing.expect(saw_sup);
    var fraction: Layout = .{};
    try layout(&fraction, "\\frac{a}{b}", Test.measure, null);
    var strokes: usize = 0;
    for (fraction.operations()) |op| if (op == .stroke) {
        strokes += 1;
    };
    try std.testing.expectEqual(@as(usize, 1), strokes);
    var root: Layout = .{};
    try layout(&root, "\\sqrt{x^2+\\alpha}", Test.measure, null);
    var reference_formula: Layout = .{};
    try layout(&reference_formula, "C = AB, \\quad C_{ij} = \\sum_{k=1}^{n} A_{ik} B_{kj}, \\quad C \\in \\mathbb{R}^{m\\times p}", Test.measure, null);
    try std.testing.expect(reference_formula.box.width > 0);
    var text_formula: Layout = .{};
    try layout(&text_formula, "\\text{where } \\mathrm{d}x = \\vec{v} \\cdot dt", Test.measure, null);
    try std.testing.expect(text_formula.box.width > 0);
    var gaussian: Layout = .{};
    try layout(&gaussian, "p(x) = \\frac{1}{\\sqrt{2 \\pi \\sigma^2}} \\exp \\left(-\\frac{(x - \\mu)^2}{2\\sigma^2} \\right)", Test.measure, null);
    try std.testing.expect(gaussian.box.width > 0);
    var kl: Layout = .{};
    try layout(&kl, "D_{KL}(P \\parallel Q) = \\int P(x) \\log \\frac{P(x)}{Q(x)} dx", Test.measure, null);
    try std.testing.expect(kl.box.width > 0);
    var matrices: Layout = .{};
    try layout(&matrices, "\\begin{bmatrix} a & b \\\\ c & d \\end{bmatrix} + \\begin{pmatrix} x & y \\\\ z & w \\end{pmatrix}", Test.measure, null);
    try std.testing.expect(matrices.box.width > 0);
    var cases: Layout = .{};
    try layout(&cases, "\\begin{cases} ax + by = c \\\\ dx + ey = f \\end{cases}", Test.measure, null);
    try std.testing.expect(cases.box.width > 0);
    var unsupported: Layout = .{};
    try std.testing.expectError(error.UnsupportedCommand, layout(&unsupported, "\\unknown", Test.measure, null));
    try std.testing.expectEqual(@as(u16, 0), unsupported.count);
    var malformed: Layout = .{};
    try std.testing.expectError(error.Invalid, layout(&malformed, "x^", Test.measure, null));
    try std.testing.expectEqual(@as(u16, 0), malformed.count);
    var too_long: [max_source_bytes + 1]u8 = undefined;
    @memset(&too_long, 'x');
    try std.testing.expectError(error.TooLong, layout(&malformed, &too_long, Test.measure, null));
    const InvalidMetrics = struct {
        fn measure(_: ?*anyopaque, _: u21, _: Style) Metrics {
            return .{ .width = -1, .ascent = 1, .descent = 1, .em = 1 };
        }
    };
    try std.testing.expectError(error.InvalidMetrics, layout(&malformed, "x", InvalidMetrics.measure, null));
}
