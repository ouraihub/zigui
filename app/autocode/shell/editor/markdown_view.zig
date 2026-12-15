//! Read-only preview. Local anchor navigation stays here; file and web intents go to the host.
const std = @import("std");
const ui = @import("zigui_ui");
const markdown = @import("zigui_markdown");
const Typeface = @import("autocode_settings_contract").Typeface;
const inline_view = @import("markdown_inline.zig");
const actions = @import("markdown_actions.zig");
const code_view = @import("markdown_code.zig");

pub const Typography = struct {
    prose: ?Typeface = null,
    code: ui.text_system.Font = .{},
    max_width: ?f32 = null,
    locale: @import("autocode_i18n").Locale = .en,
    actions: actions.Actions = .{},

    pub fn proseOptions(self: Typography, c: *ui.Context, kind: markdown.Kind, level: u8) ui.TextOptions {
        var opts: ui.TextOptions = .{ .wrap = true };
        if (self.prose) |face| {
            opts.size = face.size;
            opts.font = face.font;
            opts.weight = face.weight;
        }
        switch (kind) {
            .heading => {
                const scale: f32 = switch (level) {
                    1 => 1.6,
                    2 => 1.35,
                    3 => 1.22,
                    4 => 1.1,
                    else => 1,
                };
                opts.size = (opts.size orelse c.theme.font_size) * scale;
                opts.weight = stronger(opts.weight orelse .regular);
            },
            .quote => opts.color = c.theme.muted,
            else => {},
        }
        return opts;
    }

    pub fn codeOptions(self: Typography) ui.TextOptions {
        return .{
            .size = if (self.prose) |face| face.size else null,
            .weight = if (self.prose) |face| face.weight else .regular,
            .font = self.code,
            .mono = true,
        };
    }
};

fn stronger(weight: ui.text_system.Weight) ui.text_system.Weight {
    return @fromBackingInt(@intCast(@max(@backingInt(weight), @backingInt(ui.text_system.Weight.semibold))));
}

/// Draws one local document from a host-owned parser snapshot.
pub fn render(c: *ui.Context, key: []const u8, doc: *const markdown.Document, height: f32, typography: Typography) void {
    // The host can replace the selected path after the frame; retain the key in frame memory.
    c.key(c.alloc().dupe(u8, key) catch @panic("Markdown preview: out of memory"));
    const outer = ui.div(c).wFull().itemsCenter();
    defer outer.end();
    const page = ui.div(c).wFull();
    if (typography.max_width) |width| _ = page.maxW(width);
    defer page.end();
    const area = ui.scrollArea(c, "markdown-document", height);
    defer area.end();
    const list = ui.div(c).wFull().gap(c.theme.controls.gap);
    defer list.end();
    var opts = typography;
    opts.actions.viewport = area.viewport.id();
    if (opts.actions.jump == null) opts.actions.jump = c.useState(actions.Jump, page.id());
    renderBlocks(c, doc, opts);
}

/// Emit one keyed root per body block. Footnotes follow the text in citation order.
pub fn renderBlocks(c: *ui.Context, doc: *const markdown.Document, typography: Typography) void {
    const jumping = if (typography.actions.jump) |jump| jump.target != null else false;
    var top: ?ui.Id = null;
    var headings: std.ArrayList(actions.Heading) = .empty;
    var notes = @import("markdown_notes.zig").Notes.init(c.alloc(), doc, typography.locale == .zh_cn);
    var opts = typography;
    if (notes.has_definitions) opts.actions.notes = &notes;
    // An empty quoted fence and the following unquoted line can share a byte offset.
    // Append-only streams keep the ordinal of each committed block stable.
    for (doc.blocks(), 0..) |block, index| {
        if (block.kind == .footnote) continue;
        c.keyInt(index);
        const rendered = renderBlock(c, doc, block, opts);
        if (jumping) {
            if (top == null) top = rendered.id;
            if (rendered.heading) |label| headings.append(c.alloc(), .{ .label = label, .id = rendered.id }) catch
                @panic("Markdown anchors: out of memory");
        }
    }
    if (jumping) actions.reveal(c, top, headings.items, opts.actions);
    notes.draw(c, doc, opts);
}

const RenderedBlock = struct { id: ui.Id, heading: ?[]const u8 = null };

fn renderBlock(c: *ui.Context, doc: *const markdown.Document, block: markdown.Block, typography: Typography) RenderedBlock {
    const th = c.theme;
    const m = th.controls;
    const source = doc.source();
    const bytes = block.content(source, c.alloc()) catch @panic("Markdown: out of memory");
    const opts = typography.proseOptions(c, block.kind, block.level);
    const unit = (opts.size orelse th.font_size) / 2;
    const depth: usize = @min(block.quote_depth, 8);
    const indent = @as(f32, @floatFromInt(@min(24, block.indent))) * unit;
    const quote = if (depth > 0) ui.div(c).row().wFull().gap(m.gap)
        .bg(th.text.withAlpha(0.035)) else null;
    defer if (quote) |box| box.end();
    for (0..depth) |_|
        ui.div(c).w(2 * m.stroke).hFull().shrink(0).bg(th.muted.withAlpha(0.6)).end();
    const row = ui.div(c).wFull();
    defer row.end();
    c.node(row.index).style.padding.left = indent;
    var rendered: RenderedBlock = .{ .id = if (quote) |box| box.id() else row.id() };
    switch (block.kind) {
        .table => table(c, bytes, typography),
        .thematic_break => ui.divider(c),
        .footnote => unreachable,
        .math => {
            const trimmed = std.mem.trimEnd(u8, bytes, " \t\r\n");
            const tail: []const u8 = if (std.mem.startsWith(u8, trimmed, "$$")) "$$" else "\\]";
            if (trimmed.len <= 4 or !std.mem.endsWith(u8, trimmed, tail)) {
                ui.text(c, bytes, opts);
                return rendered;
            }
            const tex = std.mem.trim(u8, trimmed[2 .. trimmed.len - 2], " \t\r\n");
            const viewport = ui.div(c).wFull().scrollX().py(m.inset);
            defer viewport.end();
            if (!@import("markdown_special.zig").formula(c, tex, opts.size orelse th.font_size))
                ui.text(c, bytes, opts);
        },
        .code => {
            const lang = if (block.language) |range| range.slice(source) else "";
            code_view.draw(c, bytes, lang, typography.codeOptions(), typography.locale);
        },
        else => {
            const prefix = if (block.kind == .list_item) listPrefix(c, source, block) else "";
            const label = inline_view.draw(
                c,
                row,
                bytes,
                prefix,
                opts,
                typography.codeOptions(),
                .left,
                typography.actions,
            );
            if (block.kind == .heading) rendered.heading = label;
        },
    }
    return rendered;
}

fn listPrefix(c: *ui.Context, source: []const u8, block: markdown.Block) []const u8 {
    const check: []const u8 = if (block.checked) |done|
        (if (done) "\u{2611} " else "\u{2610} ")
    else
        "";
    if (block.marker) |marker| {
        return std.fmt.allocPrint(c.alloc(), "{s} {s}", .{ marker.slice(source), check }) catch
            @panic("Markdown list: out of memory");
    }
    return if (block.checked != null) check else "• ";
}

const tables = markdown.tables;

fn table(c: *ui.Context, bytes: []const u8, typography: Typography) void {
    const th = c.theme;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    const header = lines.next().?;
    const separator = lines.next().?;
    const count = tables.columns(header, separator) orelse
        return ui.text(c, bytes, .{ .wrap = true });
    const alignments = c.alloc().alloc(tables.Alignment, count) catch
        @panic("Markdown table: out of memory");
    var formats = tables.Cells.init(separator);
    for (alignments) |*value| value.* = tables.alignment(formats.next().?).?;
    const box = ui.div(c).wFull().border(th.border, th.controls.stroke).scrollX();
    defer box.end();
    const min_width = (typography.proseOptions(c, .table, 0).size orelse th.font_size) * 6;
    const grid = ui.div(c).wFull().minW(min_width * @as(f32, @floatFromInt(count)));
    defer grid.end();
    tableRow(c, header, alignments, true, typography);
    while (lines.next()) |line| {
        ui.divider(c);
        tableRow(c, line, alignments, false, typography);
    }
}

fn tableRow(
    c: *ui.Context,
    line: []const u8,
    alignments: []const tables.Alignment,
    header: bool,
    typography: Typography,
) void {
    const th = c.theme;
    const m = th.controls;
    const row = ui.div(c).row().wFull();
    defer row.end();
    if (header) _ = row.bg(th.surface);
    var it = tables.Cells.init(line);
    var opts = typography.proseOptions(c, .table, 0);
    if (header) opts.weight = stronger(opts.weight orelse .regular);
    for (alignments) |alignment| {
        const cell = ui.div(c).wFull().px(m.gap).py(m.inset).clip();
        defer cell.end();
        const value = it.next() orelse "";
        const content = ui.div(c).wFull();
        defer content.end();
        _ = inline_view.draw(
            c,
            content,
            value,
            "",
            opts,
            typography.codeOptions(),
            alignment,
            typography.actions,
        );
    }
}

test {
    _ = @import("markdown_navigation_test.zig");
    _ = @import("markdown_extensions_test.zig");
}

test "Agent Chat and Workspace Markdown preserve mixed document structure and styles" {
    const t = std.testing;
    const input =
        \\发布说明
        \\========
        \\
        \\### 更新 ###
        \\3. **检查**：*review* 与 ~~old~~
        \\   - [x] 下载
        \\   - [ ] 重试
        \\4) 安装
        \\
        \\* * *
        \\> 参考 [文档](https://example.test/a(b)) 和 ![示意图](local.png)
        \\
        \\| 输入 | 描述 | 结果 |
        \\| :--- | :---: | ---: |
        \\| a\|b | ``a`|b`` | **42** |
        \\| plain | **A\|B** | end |
        \\
        \\```zig
        \\const s = "**raw**";
        \\```
    ;
    const Model = struct {
        doc: markdown.Document,
        preview: bool = false,

        fn draw(model: *@This(), c: *ui.Context) void {
            if (model.preview) {
                render(c, "notes.md", &model.doc, 670, .{ .max_width = 380 });
            } else renderBlocks(c, &model.doc, .{});
        }
    };
    var model: Model = .{ .doc = .init(t.allocator) };
    defer model.doc.deinit();
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 480, .h = 720 } });
    defer tester.deinit();
    const view = ui.View.init(&model, Model.draw);
    for ([_]bool{ false, true }) |preview| {
        model.preview = preview;
        if (preview) {
            try model.doc.replace(input);
        } else {
            for (input) |byte| try model.doc.append(&.{byte});
        }
        tester.frame(view);
        const title = (try tester.node("发布说明")).content.text.style;
        try t.expect(title.size > (try tester.node("更新")).content.text.style.size);
        try tester.expectText("3. 检查：review 与 old");
        try tester.expectText("4) 安装");
        const child = try tester.find("\u{2611} 下载");
        try t.expect(child.x > (try tester.find("4) 安装")).x);
        try tester.expectText("\u{2610} 重试");
        try tester.expectText("参考 文档 和 示意图");
        try tester.expectText("const s = \"**raw**\";");
        const left = try tester.find("a|b");
        const center = try tester.find("a`|b");
        const right = try tester.find("42");
        try t.expect(left.x < center.x and center.x < right.x);
        try t.expectApproxEqAbs(left.y, right.y, 0.1);
        try t.expect(left.h < 2 * tester.ctx.text.lineHeight(.{}));
        const aligned = try tester.find("A|B");
        var centered = false;
        var italic = false;
        var struck = false;
        var separators: usize = 0;
        for (tester.ctx.nodes.items) |node| {
            if (node.semantic == .separator) separators += 1;
            if (node.content != .canvas) continue;
            for (node.content.canvas.shapes.items) |shape| switch (shape) {
                .text => |text| {
                    if (std.mem.eql(u8, text.str, "review")) italic = text.style.italic;
                    if (std.mem.eql(u8, text.str, "A|B")) {
                        const width = tester.ctx.text.width(text.str, text.style);
                        try t.expectApproxEqAbs((aligned.w - width) / 2, text.at.x, 0.01);
                        try t.expectEqual(.bold, text.style.weight);
                        centered = true;
                    }
                },
                .rect => |rect| if (rect.r.h == 1 and rect.r.w > 0) {
                    struck = true;
                },
                else => {},
            };
        }
        try t.expect(centered and italic and struck and separators >= 3);
        try t.expectEqual(@as(u32, 0), tester.ctx.duplicates);
    }
}

test "Workspace Markdown projects custom fonts and chat uses monospace inline code" {
    const t = std.testing;
    var doc = markdown.Document.init(t.allocator);
    defer doc.deinit();
    try doc.replace("# Heading\n\nBefore `inline` after [label](https://example.test).\n\n```\nfenced\n```");
    const font: ui.text_system.Font = .{ .family = "Code face", .fallbacks = &.{"Fallback"}, .features = &.{.{ .tag = "liga".*, .value = 0 }} };
    const Model = struct {
        doc: *const markdown.Document,
        styled: bool = true,
        max_width: ?f32 = 320,
        fn draw(model: *@This(), c: *ui.Context) void {
            if (model.styled) render(c, "readme.md", model.doc, 300, .{
                .prose = .{ .font = .{ .family = "Prose face" }, .size = 20, .weight = .medium },
                .code = font,
                .max_width = model.max_width,
            }) else renderBlocks(c, model.doc, .{});
        }
    };
    var model: Model = .{ .doc = &doc };
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 440, .h = 340 } });
    defer tester.deinit();
    const view = ui.View.init(&model, Model.draw);
    tester.frame(view);
    const heading = (try tester.node("Heading")).content.text.style;
    try t.expectEqual(@as(f32, 32), heading.size);
    try t.expectEqualStrings("Prose face", heading.font.family.?);
    const fenced = (try tester.node("fenced")).content.text.style;
    try t.expect(fenced.mono);
    try t.expectEqual(.medium, fenced.weight);
    try t.expectEqualDeep(font, fenced.font);
    const limited = try tester.find("Heading");
    try t.expect(limited.w <= 320 and limited.x > 0);
    model.max_width = null;
    tester.frame(view);
    const full = try tester.find("Heading");
    try t.expect(full.w > limited.w and full.x < limited.x);
    try tester.expectText("Before inline after label.");
    var inline_code = false;
    for (tester.ctx.nodes.items) |node| if (node.content == .canvas) {
        for (node.content.canvas.shapes.items) |shape| if (shape == .text and std.mem.eql(u8, shape.text.str, "inline")) {
            try t.expectEqualDeep(font, shape.text.style.font);
            inline_code = true;
        };
    };
    try t.expect(inline_code);
    model.styled = false;
    tester.frame(view);
    try tester.expectText("Before inline after label.");
    var mono = false;
    for (tester.ctx.nodes.items) |node| if (node.content == .canvas) {
        for (node.content.canvas.shapes.items) |shape| if (shape == .text and
            std.mem.eql(u8, shape.text.str, "inline"))
        {
            try t.expect(shape.text.style.mono);
            try t.expect(shape.text.style.font.family == null);
            mono = true;
        };
    };
    try t.expect(mono);
    try t.expectEqual(tester.ctx.theme.font_size, (try tester.node("fenced")).content.text.style.size);
}
