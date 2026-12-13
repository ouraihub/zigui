//! Exercise document projections through the same view and events as the editor and chat.
const std = @import("std");
const t = std.testing;
const ui = @import("zigui_ui");
const md = @import("zigui_markdown");
const view = @import("markdown_view.zig");

fn draw(doc: *md.Document, c: *ui.Context) void {
    view.render(c, "readme.md", doc, c.size.h, .{});
}

test "Agent Chat Markdown numbers notes by first use and returns to each occurrence" {
    var doc = md.Document.init(t.allocator);
    defer doc.deinit();
    try doc.replace("first[^来源] and `[^literal]`\n\n");
    for (0..15) |_| try doc.append("space\n\n");
    try doc.append("second[^b] again[^来源] unknown[^missing]\n\n");
    for (0..15) |_| try doc.append("space\n\n");
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 440, .h = 200 } });
    defer tester.deinit();
    const page = ui.View.init(&doc, draw);
    tester.frame(page);
    try tester.expectText("first[^来源] and [^literal]");
    try doc.append("[^b]: second note\n[^来源]: **reference**\n    continuation\n" ++
        "[^literal]: unused\n[^来源]: duplicate");
    tester.frame(page);
    try tester.expectText("first[1] and [^literal]");
    try tester.expectText("second[2] again[1] unknown[^missing]");
    try tester.expectText("[^literal]: unused");
    try tester.expectText("[^来源]: duplicate");
    const first = try tester.find("reference\ncontinuation");
    try t.expect(first.y < (try tester.find("second note")).y);
    const viewport = (try tester.node("markdown-document")).id;
    try tester.click("Footnote 1, reference 1");
    const bottom = tester.ctx.scrollOffset(viewport).y;
    try t.expect(bottom > 400);
    try tester.click("Back to reference 1.2");
    const middle = tester.ctx.scrollOffset(viewport).y;
    try t.expect(middle > 0 and middle < bottom);
    try tester.click("Footnote 1, reference 2");
    try t.expectApproxEqAbs(bottom, tester.ctx.scrollOffset(viewport).y, 0.01);
    try tester.click("Back to reference 1.1");
    try t.expect(tester.ctx.scrollOffset(viewport).y < 10);
    try t.expectEqual(@as(u32, 0), tester.ctx.duplicates);
}

test "Agent Chat Markdown a note and a heading before a wide equation have distinct targets" {
    var doc = md.Document.init(t.allocator);
    defer doc.deinit();
    try doc.replace("[^a]: a note\n[go](#destination) [^a]\n\n");
    for (0..15) |_| try doc.append("space\n\n");
    const tex = "\\frac{abcdefghijklm}{x^2+1} + \\sqrt{a^2+b^2} + 100";
    try doc.append("## Destination\n\n$$" ++ tex ++ "$$\n");
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 170, .h = 200 } });
    defer tester.deinit();
    tester.frame(ui.View.init(&doc, draw));
    try tester.click("go");
    try t.expect((try tester.find("Destination")).y < 200);
    const equation = try tester.node(tex);
    try t.expect(equation.content == .canvas and equation.rect.w > 170);
    try t.expect(equation.rect.h > 2 * tester.ctx.theme.font_size);
}

test "Agent Chat Markdown fenced flowcharts copy source, unsupported diagrams stay literal" {
    var doc = md.Document.init(t.allocator);
    defer doc.deinit();
    const chart = "flowchart TD\nA[提交] --> B{通过?}\nB -->|是| C(发布)\nB -->|否| A";
    try doc.replace("```mermaid\n" ++ chart ++ "\n```");
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 460, .h = 480 } });
    defer tester.deinit();
    const page = ui.View.init(&doc, draw);
    tester.frame(page);
    const figure = try tester.node(chart);
    try t.expect(figure.content == .canvas);
    var decision = false;
    for (figure.content.canvas.shapes.items) |shape| {
        if (shape == .text and std.mem.eql(u8, shape.text.str, "通过?")) decision = true;
    }
    try t.expect(decision);
    try tester.click("Copy code");
    try t.expectEqualStrings(chart ++ "\n", tester.clip.text.?);
    const other = "sequenceDiagram\nAlice->>Bob: Hello";
    try doc.replace("```mermaid\n" ++ other ++ "\n```");
    tester.frame(page);
    try t.expect((try tester.node(other)).content == .text);
    try tester.click("Copy code");
    try t.expectEqualStrings(other ++ "\n", tester.clip.text.?);
}

test "Agent Chat Markdown inline formulas keep literal code and unsupported TeX readable" {
    var doc = md.Document.init(t.allocator);
    defer doc.deinit();
    const body = "$x^2$ vs `$x^2$`";
    try doc.replace(body ++ "\n\n$$\\unknown{abc}$$\n\n```math\n\\frac{1}{2}\n```");
    var tester = try ui.Tester.init(t.allocator, .{});
    defer tester.deinit();
    tester.frame(ui.View.init(&doc, draw));
    try tester.expectText("$$\\unknown{abc}$$");
    try t.expect((try tester.node("\\frac{1}{2}")).content == .canvas);
    try tester.click("Copy code");
    try t.expectEqualStrings("\\frac{1}{2}\n", tester.clip.text.?);
    var raised = false;
    var literal = false;
    for (tester.ctx.nodes.items) |n| if (n.content == .canvas) {
        for (n.content.canvas.shapes.items) |shape| if (shape == .text) {
            const ink = shape.text;
            if (ink.style.mono and std.mem.eql(u8, ink.str, "$x^2$")) literal = true;
            if (std.mem.eql(u8, ink.str, "2") and ink.style.size < tester.ctx.theme.font_size and
                ink.at.y < tester.ctx.theme.font_size / 2) raised = true;
        };
    };
    try t.expect(raised and literal);
}
