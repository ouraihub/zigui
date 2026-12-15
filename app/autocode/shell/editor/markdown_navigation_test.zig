//! Real layout, gesture dispatch and frame lifetime with in-memory destinations.
const std = @import("std");
const ui = @import("zigui_ui");
const md = @import("zigui_markdown");
const view = @import("markdown_view.zig");
const t = std.testing;

const Page = struct {
    doc: md.Document,
    opens: usize = 0,
    correct_target: bool = false,
    pixels: [600 * 2]u32 = @splat(0xff012345),

    fn draw(self: *@This(), c: *ui.Context) void {
        view.render(c, "docs/index.md", &self.doc, 240, .{ .actions = .{
            .base = "docs/index.md",
            .resources = .{ .context = self, .image = image, .open = open },
        } });
    }

    fn image(ptr: *anyopaque, _: ?[]const u8, dest: []const u8) ?ui.Image {
        const self: *Page = @ptrCast(@alignCast(ptr));
        if (!std.mem.eql(u8, dest, "figure.png")) return null;
        return .{ .w = 600, .h = 2, .pixels = &self.pixels };
    }

    fn open(ptr: *anyopaque, base: ?[]const u8, dest: []const u8) void {
        const self: *Page = @ptrCast(@alignCast(ptr));
        self.opens += 1;
        self.correct_target = std.mem.eql(u8, base.?, "docs/index.md") and
            std.mem.eql(u8, dest, "https://example.test/page");
    }
};

test "Agent Chat Markdown links activate only on explicit gestures and images preserve aspect" {
    var page = Page{ .doc = md.Document.init(t.allocator) };
    defer page.doc.deinit();
    try page.doc.replace("前文 [**文档**](https://example.test/page) 后文\n\n" ++
        "before ![diagram](figure.png) after\n\n![missing](bad.png)");
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 320, .h = 260 } });
    defer tester.deinit();
    tester.frame(ui.View.init(&page, Page.draw));
    try tester.expectText("前文 文档 后文");
    const pic = try tester.node("diagram");
    try t.expect(pic.content == .image and pic.rect.w < 320);
    try t.expectApproxEqAbs(pic.rect.w / 300, pic.rect.h, 0.01);
    try tester.expectText("before");
    try tester.expectText("after");
    try tester.expectText("missing");
    try t.expectEqual(@as(usize, 0), page.opens);
    try tester.click("文档");
    try t.expect(page.opens == 1 and page.correct_target);
    tester.key(.enter, .{});
    try t.expect(page.opens == 2 and page.correct_target);
    try t.expectEqual(@as(u32, 0), tester.ctx.duplicates);
}

test "Agent Chat Markdown local anchors scroll to duplicate formatted headings without opening" {
    var page = Page{ .doc = md.Document.init(t.allocator) };
    defer page.doc.deinit();
    try page.doc.replace("[跳转](#目标-heading-1)\n\n## 目标 **Heading**\n\n");
    for (0..25) |_| try page.doc.append("more text\n\n");
    // An image before the formatted label gives this heading multiple content boxes.
    try page.doc.append("> > ## ![目标 Heading](figure.png) **Heading**\n\nfinish");
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 320, .h = 260 } });
    defer tester.deinit();
    tester.frame(ui.View.init(&page, Page.draw));
    const id = (try tester.node("markdown-document")).id;
    try t.expectEqual(@as(f32, 0), tester.ctx.scrollOffset(id).y);
    try tester.click("跳转");
    try t.expect(tester.ctx.scrollOffset(id).y > 200 and page.opens == 0);
}

test "Agent Chat Markdown aligns continued list paragraphs and nested quote content" {
    var page = Page{ .doc = md.Document.init(t.allocator) };
    defer page.doc.deinit();
    try page.doc.replace("1. first\n   - nested\n\n     continued\n\n" ++
        "     - deep\n\n> outer\n> > inner\n> > - quoted\n\n> ```zig\noutside");
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 480, .h = 260 } });
    defer tester.deinit();
    tester.frame(ui.View.init(&page, Page.draw));
    const first = try tester.find("1. first");
    const nested = try tester.find("• nested");
    try t.expect(first.x < nested.x);
    try t.expect((try tester.find("continued")).x > nested.x);
    try t.expect((try tester.find("• deep")).x > nested.x);
    try t.expect((try tester.find("outer")).x < (try tester.find("inner")).x);
    try tester.expectText("• quoted");
    try tester.expectText("outside");
    try t.expectEqual(@as(u32, 0), tester.ctx.duplicates);
}
