//! Read-only Markdown code for preview and Agent Chat. Keep the toolbar outside the
//! horizontal viewport and expose the entire displayed body as one accessible text node.
const std = @import("std");
const ui = @import("zigui_ui");
const Locale = @import("autocode_i18n").Locale;
const settings = @import("autocode_settings_contract");
const syntax = @import("markdown_code_syntax.zig");

/// `bytes` is the literal body including its final line ending, not the delimiters.
/// The body, language and code face are borrowed for this frame only.
pub fn draw(
    c: *ui.Context,
    bytes: []const u8,
    language: []const u8,
    opts: ui.TextOptions,
    locale: Locale,
) void {
    const th = c.theme;
    const m = th.controls;
    const box = ui.div(c).wFull().shrink(0).p(m.gap).gap(m.inset)
        .rounded(th.radius).bg(th.surface);
    defer box.end();
    toolbar(c, bytes, language, locale);

    const viewport = ui.div(c).wFull().scrollX();
    defer viewport.end();
    // A line terminator before the closing fence isn't another row. Keep all other
    // whitespace (including intentional blank rows) and never trim the clipboard input.
    const text = std.mem.cutSuffix(u8, bytes, "\r\n") orelse
        std.mem.cutSuffix(u8, bytes, "\n") orelse bytes;
    if (@import("markdown_special.zig").fence(c, language, text, opts.size orelse th.font_size))
        return;
    var code = opts;
    code.wrap = false;
    code.truncate = false;
    code.mono = true;
    const spans = syntax.highlight(c.alloc(), text, language) orelse return ui.text(c, text, code);
    highlighted(c, text, spans, code);
}

const Feedback = struct {
    until: u64 = 0,
    body_hash: u64 = 0,
    success: bool = false,
};

fn toolbar(c: *ui.Context, bytes: []const u8, language: []const u8, locale: Locale) void {
    const m = c.theme.controls;
    const header = ui.div(c).row().wFull().itemsCenter().gap(m.inset);
    defer header.end();
    if (language.len != 0) {
        const caption = ui.div(c).wFull().clip();
        defer caption.end();
        ui.text(c, language, .{ .color = c.theme.muted, .mono = true, .truncate = true });
    } else ui.spacer(c);

    const state = c.useState(Feedback, header.id());
    const zh = locale == .zh_cn;
    var label: []const u8 = if (zh) "复制" else "Copy";
    if (state.until > c.time_ms) {
        // A streaming response may reuse the block id for a different body.
        if (state.body_hash != std.hash.Wyhash.hash(0, bytes)) {
            state.until = 0;
        } else {
            const delay: u32 = @intCast(state.until - c.time_ms);
            c.frame_after_ms = @min(c.frame_after_ms orelse delay, delay);
            label = if (state.success)
                (if (zh) "已复制" else "Copied")
            else
                (if (zh) "复制失败" else "Copy failed");
        }
    }
    if (ui.button(c, label, .{
        .key = "markdown-code-copy",
        .accessible_name = if (zh) "复制代码" else "Copy code",
        .variant = .ghost,
        .pad_x = m.gap,
        .truncate = true,
    }).clicked) {
        state.* = .{
            .success = if (c.clipboard) |clip| clip.write(bytes) else false,
            .until = c.time_ms +| 2000,
            .body_hash = std.hash.Wyhash.hash(0, bytes),
        };
    }
}

fn highlighted(
    c: *ui.Context,
    text: []const u8,
    spans: []const settings.HighlightSpan,
    opts: ui.TextOptions,
) void {
    const th = c.theme;
    const palette: settings.SyntaxPalette = .{
        .dark = ui.contrast.luminance(th.text) > ui.contrast.luminance(th.surface),
    };
    const index: u32 = @intCast(c.nodes.items.len);
    const canvas = ui.canvas(c, .{});
    var style = th.textStyle(.{
        .size = opts.size,
        .weight = opts.weight,
        .font = opts.font,
        .mono = opts.mono,
    });
    if (std.mem.indexOfScalar(u8, text, '\t') != null) {
        style.tab_stop = @max(1, c.text.width("    ", style));
    }
    const base = opts.color orelse th.text;
    var flow: Flow = .{
        .canvas = canvas,
        .style = style,
        .line_height = c.text.lineHeight(style),
    };
    for (spans) |span| {
        flow.write(text, span.start, base);
        flow.write(text, span.end, palette.color(span.scope) orelse base);
    }
    flow.write(text, text.len, base);
    const node = c.node(index);
    node.style.width = .{ .px = @max(1, flow.width, flow.x) };
    node.style.height = .{ .px = flow.y + flow.line_height };
    node.name = text;
    node.semantic = .text;
}

// A scope can cross line breaks. Measure the exact runs painted, not the window width.
const Flow = struct {
    canvas: *ui.Canvas,
    style: ui.text_system.TextStyle,
    line_height: f32,
    x: f32 = 0,
    y: f32 = 0,
    width: f32 = 0,
    at: usize = 0,

    fn write(self: *Flow, text: []const u8, limit: usize, color: ui.Color) void {
        while (self.at < limit) {
            const stop = std.mem.indexOfAnyPos(u8, text[0..limit], self.at, "\n\t") orelse limit;
            // A line comment may include the CR but not the LF.
            const newline = stop < text.len and text[stop] == '\n';
            const crlf = newline and stop > self.at and text[stop - 1] == '\r';
            const end = if (crlf) stop - 1 else stop;
            if (end > self.at) {
                const run = text[self.at..end];
                self.canvas.text(.{ .x = self.x, .y = self.y }, run, self.style, color);
                self.x += self.canvas.textWidth(run, self.style);
            }
            self.at = stop;
            if (stop == limit) return;
            self.at += 1;
            if (newline) {
                self.width = @max(self.width, self.x);
                self.x = 0;
                self.y += self.line_height;
            } else {
                // Tab stops are relative to the line, not the current color run.
                const tab = self.style.tab_stop;
                self.x = (@floor(self.x / tab) + 1) * tab;
            }
        }
    }
};

const Fixture = struct {
    body: []const u8,
    lang: []const u8,
    locale: Locale = .en,

    fn render(self: *@This(), c: *ui.Context) void {
        draw(c, self.body, self.lang, .{
            .font = .{ .family = "Code face" },
            .weight = .medium,
            .size = 16,
            .mono = true,
        }, self.locale);
    }
};

test "Agent Chat fenced code keeps spaces, styled UTF-8 and blank rows while scrolling" {
    const t = std.testing;
    const text = "\tconst 名 = \"// 你好\";  \r\n\r\n" ++
        "// long comment past the viewport with two trailing spaces  \r\n";
    var model: Fixture = .{ .body = text ++ "\r\n", .lang = "Zig" };
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 200, .h = 180 } });
    defer tester.deinit();
    const view = ui.View.init(&model, Fixture.render);
    tester.frame(view);
    const node = try tester.node(text);
    try t.expect(node.semantic == .text and node.content == .canvas);
    const palette: settings.SyntaxPalette = .{};
    const line = tester.ctx.text.lineHeight(.{ .size = 16 });
    try t.expectApproxEqAbs(4 * line, node.rect.h, 0.01);
    var keyword = false;
    var string = false;
    var comment = false;
    for (node.content.canvas.shapes.items) |shape| {
        const run = shape.text;
        try t.expect(run.style.mono and run.style.weight == .medium);
        try t.expectEqualStrings("Code face", run.style.font.family.?);
        try t.expect(std.unicode.utf8ValidateSlice(run.str));
        if (std.mem.eql(u8, run.str, "const")) {
            try t.expectApproxEqAbs(tester.ctx.text.width("    ", run.style), run.at.x, 0.01);
            keyword = std.meta.eql(run.color, palette.color("keyword").?);
        }
        if (std.mem.eql(u8, run.str, "\"// 你好\"")) {
            string = std.meta.eql(run.color, palette.color("string").?);
        }
        if (std.mem.startsWith(u8, run.str, "// long")) {
            try t.expect(std.mem.endsWith(u8, run.str, "  "));
            try t.expectApproxEqAbs(2 * line, run.at.y, 0.01);
            comment = std.meta.eql(run.color, palette.color("comment").?);
        }
    }
    try t.expect(keyword and string and comment);
    const copy = try tester.find("Copy code");
    try tester.expectText("Zig");
    tester.scrollAt(.{ .x = 50, .y = node.rect.center().y }, .{ .x = 60 });
    try t.expectApproxEqAbs(node.rect.x - 60, (try tester.find(text)).x, 0.01);
    try t.expectEqualDeep(copy, try tester.find("Copy code"));
    try tester.click("Copy code");
    try t.expectEqualStrings(model.body, tester.clip.text.?);
    try tester.expectText("Copied");
    model.body = "const changed = 2;";
    tester.frame(view);
    try tester.expectText("Copy");
    try t.expect(!tester.has("Copied"));
}

test "Agent Chat copy handles missing and rejected clipboards, retry and localized expiry" {
    const t = std.testing;
    const Reject = struct {
        fn read(_: *anyopaque, _: std.mem.Allocator) ?[]const u8 {
            return null;
        }
        fn write(_: *anyopaque, _: []const u8) bool {
            return false;
        }
    };
    var model: Fixture = .{ .body = "fenced\n", .lang = "" };
    var tester = try ui.Tester.init(t.allocator, .{});
    defer tester.deinit();
    const view = ui.View.init(&model, Fixture.render);
    tester.ctx.clipboard = null;
    tester.frame(view);
    const style = (try tester.node("fenced")).content.text.style;
    try t.expect(style.mono and style.weight == .medium);
    try t.expectEqualStrings("Code face", style.font.family.?);
    try tester.click("Copy code");
    try tester.expectText("Copy failed");
    model.locale = .zh_cn;
    model.body = "  \n\t\n";
    tester.ctx.clipboard = .{
        .ptr = &model,
        .vtable = &.{ .read = Reject.read, .write = Reject.write },
    };
    tester.frame(view);
    try tester.expectText("复制");
    try tester.click("复制代码");
    try tester.expectText("复制失败");
    try t.expect(tester.clip.text == null);
    tester.ctx.clipboard = tester.clip.clipboard();
    try tester.click("复制代码");
    try tester.expectText("已复制");
    try t.expectEqualStrings(model.body, tester.clip.text.?);
    tester.ctx.time_ms += tester.ctx.frame_after_ms.?;
    tester.frame(view);
    try tester.expectText("复制");
    try t.expect(!tester.has("已复制"));
}

test "Agent Chat empty streaming fence copies no delimiter or synthetic newline" {
    const t = std.testing;
    var model: Fixture = .{ .body = "", .lang = "zig" };
    var tester = try ui.Tester.init(t.allocator, .{});
    defer tester.deinit();
    const view = ui.View.init(&model, Fixture.render);
    tester.frame(view);
    try tester.click("Copy code");
    try t.expectEqualStrings("", tester.clip.text.?);
    model.body = "\n";
    tester.frame(view);
    try tester.expectText("Copy");
    tester.key(.enter, .{});
    try t.expectEqualStrings("\n", tester.clip.text.?);
    try tester.expectText("Copied");
}

test "Agent Chat unknown, oversized and token-dense fences fall back without truncating" {
    const t = std.testing;
    var model: Fixture = .{ .body = "  **literal**  \n\n", .lang = "unknown+lang" };
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 180, .h = 160 } });
    defer tester.deinit();
    const view = ui.View.init(&model, Fixture.render);
    tester.frame(view);
    try tester.expectText(model.lang);
    try t.expect((try tester.node("  **literal**  \n")).content == .text);
    try tester.click("Copy code");
    try t.expectEqualStrings(model.body, tester.clip.text.?);
    model.lang = "js";
    const padding: [33000]u8 = @splat(' ');
    const dense: [1100][2]u8 = @splat("1,".*);
    for ([_][]const u8{ "const " ++ padding ++ "end", std.mem.asBytes(&dense) }) |body| {
        model.body = body;
        tester.frame(view);
        const node = try tester.node(body);
        try t.expect(node.content == .text and !node.content.text.style.wrap);
        try t.expect(!node.content.text.style.truncate);
        tester.scrollAt(.{ .x = 50, .y = node.rect.center().y }, .{ .x = 50 });
        try t.expectApproxEqAbs(node.rect.x - 50, (try tester.find(body)).x, 0.01);
        try tester.click("Copy code");
        try t.expectEqualStrings(body, tester.clip.text.?);
    }
}

test "Agent Chat common languages color literal tokens even in incomplete streamed fences" {
    const t = std.testing;
    var model: Fixture = .{ .lang = "", .body = "" };
    var tester = try ui.Tester.init(t.allocator, .{ .theme = .dark });
    defer tester.deinit();
    const view = ui.View.init(&model, Fixture.render);
    const palette: settings.SyntaxPalette = .{ .dark = true };
    const Case = struct { []const u8, []const u8, []const u8, []const u8 };
    for ([_]Case{
        .{ "TSX", "interface Box {", "interface", "keyword" },
        .{ "js", "let s = `first\n// literal", "// literal", "string" },
        .{ "py", "print(4 // 2) # note", "# note", "comment" },
        .{ "python", "s = '''one\n# two", "# two", "string" },
        .{ "JSON", "{\"x\": -1.5e-4}", "-1.5e-4", "number" },
        .{ "jsonc", "{\"key\" : true}", "\"key\"", "property" },
        .{ "c", "/* note\nint i;", "int i;", "comment" },
        .{ "C++", "namespace example {", "namespace", "keyword" },
        .{ "bash", "echo \"$v\" # tail", "echo", "keyword" },
        .{ "SQL", "sElEcT 'it''s -- ok'", "sElEcT", "keyword" },
        .{ "rs", "fn get<'a>() -> &'a str", "fn", "keyword" },
        .{ "go", "package main", "package", "keyword" },
    }) |case| {
        model.lang = case[0];
        model.body = case[1];
        tester.frame(view);
        const node = try tester.node(model.body);
        try t.expect(node.content == .canvas and node.semantic == .text);
        for (node.content.canvas.shapes.items) |shape| {
            if (!std.mem.eql(u8, shape.text.str, case[2])) continue;
            try t.expectEqualDeep(palette.color(case[3]).?, shape.text.color);
            break;
        } else return error.MissingHighlightedRun;
    }
}

test "Agent Chat copy targets the selected fence and keeps feedback local" {
    const t = std.testing;
    const Pair = struct {
        fn render(_: *@This(), c: *ui.Context) void {
            c.keyInt(10);
            draw(c, "const x = 1;\n", "zig", .{}, .en);
            c.keyInt(40);
            draw(c, "const x = 1;\r\n", "zig", .{}, .en);
        }
    };
    var pair: Pair = .{};
    var tester = try ui.Tester.init(t.allocator, .{});
    defer tester.deinit();
    tester.frame(ui.View.init(&pair, Pair.render));
    var second: ?ui.Rect = null;
    for (tester.ctx.nodes.items) |node| {
        if (node.semantic == .button and std.mem.eql(u8, node.name orelse "", "Copy code"))
            second = node.rect;
    }
    tester.clickAt((second orelse return error.MissingCopy).center());
    try t.expectEqualStrings("const x = 1;\r\n", tester.clip.text.?);
    try t.expect((try tester.find("Copy")).y < (try tester.find("Copied")).y);
    try t.expectEqual(@as(u32, 0), tester.ctx.duplicates);
}
