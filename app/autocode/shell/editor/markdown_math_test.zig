const std = @import("std");
const ui = @import("zigui_ui");
const math = @import("markdown_math.zig");
const t = std.testing;

fn find(canvas: *ui.Canvas, bytes: []const u8) !usize {
    for (canvas.shapes.items, 0..) |shape, i| {
        if (shape == .text and std.mem.eql(u8, shape.text.str, bytes)) return i;
    }
    return error.MissingText;
}

test "Agent Chat Markdown scripts share a column and paint at the requested offset" {
    var tester = try ui.Tester.init(t.allocator, .{});
    defer tester.deinit();
    const c = &tester.ctx;
    var canvas = ui.Canvas{ .c = c };
    const box = math.layout(c, "x_i^2", .{}, false).?;
    box.paint(&canvas, 31, 47, .white);
    const items = canvas.shapes.items;
    const base = items[try find(&canvas, "x")].text;
    const sub = items[try find(&canvas, "i")].text;
    const sup = items[try find(&canvas, "2")].text;
    try t.expectApproxEqAbs(@as(f32, 31), base.at.x, 0.01);
    try t.expectApproxEqAbs(@as(f32, 47), sup.at.y, 0.01);
    try t.expectApproxEqAbs(sub.at.x, sup.at.x, 0.01);
    try t.expect(sub.at.y > base.at.y and base.at.y > sup.at.y);
    try t.expect(sup.style.size < base.style.size and sub.style.size < base.style.size);
    try t.expectApproxEqAbs(47 + box.height, sub.at.y + c.text.lineHeight(sub.style), 0.01);
}

test "Agent Chat Markdown radical and fraction keep numerator and denominator across the rule" {
    var tester = try ui.Tester.init(t.allocator, .{});
    defer tester.deinit();
    const c = &tester.ctx;
    var canvas = ui.Canvas{ .c = c };
    const box = math.layout(c, "\\sqrt[3]{\\frac{\\alpha}{\\mathbb{R}}}", .{}, true).?;
    box.paint(&canvas, 5, 12, .black);
    const items = canvas.shapes.items;
    const num = items[try find(&canvas, "α")].text;
    const den = items[try find(&canvas, "ℝ")].text;
    const index = items[try find(&canvas, "3")].text;
    try t.expect(index.at.x < num.at.x and index.style.size < num.style.size);
    var fraction = false;
    var radical = false;
    for (items) |item| {
        if (item != .segment) continue;
        const line = item.segment;
        if (line.a.y != line.b.y) continue;
        if (line.a.y < num.at.y and line.a.x < num.at.x) radical = true;
        if (line.a.y > num.at.y + c.text.lineHeight(num.style) and line.a.y < den.at.y)
            fraction = true;
    }
    try t.expect(fraction and radical);
}

test "Agent Chat Markdown limits stack in display but not inline" {
    var tester = try ui.Tester.init(t.allocator, .{});
    defer tester.deinit();
    const c = &tester.ctx;
    for ([_]bool{ true, false }) |display| {
        var canvas = ui.Canvas{ .c = c };
        const box = math.layout(c, "\\sum_{i=0}^{n}i", .{}, display).?;
        box.paint(&canvas, 0, 0, .black);
        const items = canvas.shapes.items;
        const op = items[try find(&canvas, "∑")].text;
        const upper = items[try find(&canvas, "n")].text;
        const right = op.at.x + c.text.width(op.str, op.style);
        if (display) {
            try t.expect(upper.at.x < right and upper.at.y < op.at.y);
        } else try t.expect(upper.at.x >= right);
    }
}

test "Agent Chat Markdown aligned rows share relation positions after a tall left cell" {
    var tester = try ui.Tester.init(t.allocator, .{});
    defer tester.deinit();
    const c = &tester.ctx;
    var canvas = ui.Canvas{ .c = c };
    const box = math.layout(c,
        \\ \begin{aligned} \begin{bmatrix}a&b\\c&d\end{bmatrix} &= X \\ z &\le Y \end{aligned}
    , .{}, true).?;
    box.paint(&canvas, 0, 0, .black);
    const items = canvas.shapes.items;
    const first = items[try find(&canvas, "=")].text;
    const second = items[try find(&canvas, "≤")].text;
    const bottom = items[try find(&canvas, "d")].text;
    try t.expectApproxEqAbs(first.at.x, second.at.x, 0.01);
    try t.expect(second.at.y >= bottom.at.y + c.text.lineHeight(bottom.style));
}

test "Agent Chat Markdown prose preserves spaces and font changes stay local" {
    var tester = try ui.Tester.init(t.allocator, .{});
    defer tester.deinit();
    const c = &tester.ctx;
    var canvas = ui.Canvas{ .c = c };
    const box = math.layout(c, "\\mathbf{v}\\text{ at 50\\% of }x", .{}, false).?;
    box.paint(&canvas, 0, 0, .black);
    const items = canvas.shapes.items;
    const bold = items[try find(&canvas, "v")].text;
    const prose = items[try find(&canvas, " at 50% of ")].text;
    const variable = items[try find(&canvas, "x")].text;
    try t.expect(bold.style.weight == .bold and prose.style.weight != .bold);
    try t.expect(!prose.style.italic and variable.style.italic);
}
test "Agent Chat Markdown incomplete or excessive TeX falls back as a whole" {
    var tester = try ui.Tester.init(t.allocator, .{});
    defer tester.deinit();
    const deep: [80]u8 = @splat('{');
    const close: [80]u8 = @splat('}');
    const long: [9000]u8 = @splat('x');
    for ([_][]const u8{
        "",                      " }",             "x_",                             "x^2^3",                            "\\frac{a}", "\\sqrt[3{x}",          "\\left(x",
        "\\left( x \\rightfoo)", "a+\\unknown{x}", "\\begin{matrix}a&b\\end{cases}", "\\begin{array}{l}x&y\\end{array}", "x\xff",     &deep ++ "x" ++ &close, &long,
    }) |tex| try t.expect(math.layout(&tester.ctx, tex, .{}, false) == null);
}
