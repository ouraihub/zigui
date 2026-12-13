//! Native read-only preview. Links are displayed, never opened or fetched by rendering.
const std = @import("std");
const ui = @import("zigui_ui");
const markdown = @import("zigui_markdown");
const Typeface = @import("autocode_settings_contract").Typeface;
const TextStyle = ui.text_system.TextStyle;

pub const Typography = struct {
    prose: ?Typeface = null,
    code: ui.text_system.Font = .{},
    max_width: ?f32 = null,

    fn proseOptions(self: Typography, c: *ui.Context, kind: markdown.Kind, level: u8) ui.TextOptions {
        var opts: ui.TextOptions = .{ .wrap = true };
        if (self.prose) |face| {
            opts.size = face.size;
            opts.font = face.font;
            opts.weight = face.weight;
        }
        switch (kind) {
            .heading => {
                opts.size = (opts.size orelse c.theme.font_size) * (if (level == 1) @as(f32, 1.6) else 1.22);
                opts.weight = stronger(opts.weight orelse .regular);
            },
            .quote => opts.color = c.theme.muted,
            else => {},
        }
        return opts;
    }

    fn codeOptions(self: Typography) ui.TextOptions {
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
    renderStyledBlocks(c, doc, typography);
}

/// Emits document blocks in the caller's layout. `doc` must outlive the frame.
pub fn renderBlocks(c: *ui.Context, doc: *const markdown.Document) void {
    renderStyledBlocks(c, doc, .{});
}

fn renderStyledBlocks(c: *ui.Context, doc: *const markdown.Document, typography: Typography) void {
    for (doc.blocks()) |block| {
        c.keyInt(block.text.start);
        renderBlock(c, doc, block, typography);
    }
}

fn renderBlock(c: *ui.Context, doc: *const markdown.Document, block: markdown.Block, typography: Typography) void {
    const th = c.theme;
    const m = th.controls;
    const bytes = block.text.slice(doc.source());
    switch (block.kind) {
        .table => table(c, bytes, typography),
        .code => {
            const code = ui.div(c).wFull().p(m.gap).rounded(th.radius).bg(th.surface).scrollX();
            defer code.end();
            ui.text(c, std.mem.trimEnd(u8, bytes, "\r\n"), typography.codeOptions());
        },
        else => {
            const row = ui.div(c).wFull();
            defer row.end();
            const opts = typography.proseOptions(c, block.kind, block.level);
            const prefix: []const u8 = switch (block.kind) {
                .list_item => "• ",
                .quote => "│ ",
                else => "",
            };
            const display = displayText(c, doc, block, prefix, typography.prose != null or typography.code.family != null or
                typography.code.fallbacks.len != 0 or typography.code.features.len != 0);
            if (display.code.len == 0) {
                ui.text(c, display.bytes, opts);
            } else {
                _ = row.clip();
                renderInline(c, row, display, opts, typography.codeOptions());
            }
        },
    }
}

const DisplayText = struct {
    bytes: []const u8,
    code: []const markdown.Range = &.{},
};

fn textStyle(c: *ui.Context, opts: ui.TextOptions) TextStyle {
    var style = c.theme.textStyle(.{ .size = opts.size, .weight = opts.weight, .font = opts.font, .mono = opts.mono });
    style.wrap = true;
    return style;
}

fn renderInline(c: *ui.Context, row: ui.Div, display: DisplayText, prose_opts: ui.TextOptions, code_opts: ui.TextOptions) void {
    const prose = textStyle(c, prose_opts);
    const code = textStyle(c, code_opts);
    const guess = @max(1, @min(736, c.size.w) - c.theme.controls.gap);
    const previous = c.rectOf(row.id());
    const width = if (previous) |rect| @max(1, rect.w) else guess;
    // A second build can use the measured viewport (including a resized dock).
    const measured = c.useState(struct { width: f32 = 0, window_width: f32 = 0 }, row.id());
    if (previous == null or measured.width != width or measured.window_width != c.size.w) {
        measured.* = .{ .width = width, .window_width = c.size.w };
        c.changed = true;
    }
    const canvas_index: u32 = @intCast(c.nodes.items.len);
    const canvas = ui.canvas(c, .{ .width = .fill });
    const ink = prose_opts.color orelse c.theme.text;
    var x: f32 = 0;
    var y: f32 = 0;
    const line_h = @max(c.text.lineHeight(prose), c.text.lineHeight(code));
    var from: usize = 0;
    var i: usize = 0;
    while (from < display.bytes.len) {
        const is_code = i < display.code.len and from == display.code[i].start;
        const end = if (i == display.code.len) display.bytes.len else if (is_code) display.code[i].end else display.code[i].start;
        const style = if (is_code) code else prose;
        const bytes = display.bytes[from..end];
        if (is_code) i += 1;
        from = end;
        if (x > 0) {
            const word_end = std.mem.indexOfAny(u8, bytes, " \t\r\n") orelse bytes.len;
            if (c.text.width(bytes[0..word_end], style) > width - x) {
                y += line_h;
                x = 0;
            }
        }
        var remaining = bytes;
        if (x > 0) {
            const newline = std.mem.indexOfScalar(u8, bytes, '\n') orelse bytes.len;
            const head = wrap(c, bytes[0..newline], style, width - x);
            if (head.len == 0) continue;
            const first = head[0];
            const visible = std.mem.trimEnd(u8, bytes[first.start..first.end], "\r");
            if (visible.len != 0) canvas.text(.{ .x = x, .y = y + (line_h - c.text.lineHeight(style)) / 2 }, visible, style, ink);
            if (head.len == 1 and newline == bytes.len) {
                x += c.text.width(bytes, style);
                continue;
            }
            remaining = bytes[if (head.len > 1) head[1].start else newline + 1..];
            y += line_h;
        }
        x = 0;
        const lines = wrap(c, remaining, style, width);
        for (lines, 0..) |line, n| {
            const visible = std.mem.trimEnd(u8, remaining[line.start..line.end], "\r");
            if (visible.len != 0) canvas.text(.{ .y = y + (line_h - c.text.lineHeight(style)) / 2 }, visible, style, ink);
            if (n + 1 < lines.len) y += line_h else x = c.text.width(std.mem.trimEnd(u8, remaining[line.start..], "\r"), style);
        }
    }
    c.node(canvas_index).style.height = .{ .px = y + line_h };
    c.node(row.index).name = display.bytes;
    c.node(row.index).semantic = .text;
}

fn wrap(c: *ui.Context, bytes: []const u8, style: TextStyle, width: f32) []const ui.text_system.Line {
    return c.text.wrap(c.alloc(), bytes, style, @max(1, width)) catch @panic("Markdown preview: out of memory");
}

fn displayText(
    c: *ui.Context,
    doc: *const markdown.Document,
    block: markdown.Block,
    prefix: []const u8,
    styled: bool,
) DisplayText {
    var items = doc.inlines(block);
    var next = items.next();
    if (next == null and prefix.len == 0) return .{ .bytes = block.text.slice(doc.source()) };
    const source = doc.source();
    // Labels and code contents take no more space than their original Markdown.
    const buf = c.alloc().alloc(u8, prefix.len + block.text.end - block.text.start) catch
        @panic("Markdown preview: out of memory");
    @memcpy(buf[0..prefix.len], prefix);
    var written = prefix.len;
    var from = block.text.start;
    var code: std.ArrayList(markdown.Range) = .empty;
    while (next) |span| : (next = items.next()) {
        if (span.source.start < from or span.source.end > block.text.end) break;
        const before = source[from..span.source.start];
        const label = span.text.slice(source);
        @memcpy(buf[written..][0..before.len], before);
        written += before.len;
        if (styled and span.kind == .code and label.len != 0)
            code.append(c.alloc(), .{ .start = written, .end = written + label.len }) catch @panic("Markdown preview: out of memory");
        @memcpy(buf[written..][0..label.len], label);
        written += label.len;
        from = span.source.end;
    }
    const tail = source[from..block.text.end];
    @memcpy(buf[written..][0..tail.len], tail);
    return .{ .bytes = buf[0 .. written + tail.len], .code = code.items };
}

fn cells(line: []const u8) std.mem.SplitIterator(u8, .scalar) {
    var content = std.mem.trim(u8, line, " \t\r");
    if (std.mem.startsWith(u8, content, "|")) content = content[1..];
    if (std.mem.endsWith(u8, content, "|")) content = content[0 .. content.len - 1];
    return std.mem.splitScalar(u8, content, '|');
}

fn table(c: *ui.Context, bytes: []const u8, typography: Typography) void {
    const th = c.theme;
    const m = th.controls;
    const box = ui.div(c).wFull().border(th.border, m.stroke).clip();
    defer box.end();
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    const header = lines.next() orelse return;
    var headings = cells(header);
    var columns: usize = 0;
    while (headings.next() != null) columns += 1;
    tableRow(c, header, columns, true, typography);
    _ = lines.next(); // the Markdown delimiter is not a visible row
    while (lines.next()) |line| {
        ui.divider(c);
        tableRow(c, line, columns, false, typography);
    }
}

fn tableRow(c: *ui.Context, line: []const u8, columns: usize, header: bool, typography: Typography) void {
    const th = c.theme;
    const m = th.controls;
    const row = ui.div(c).row().wFull();
    defer row.end();
    if (header) _ = row.bg(th.surface);
    var it = cells(line);
    for (0..columns) |_| {
        const cell = ui.div(c).w(0).grow(1).px(m.gap).py(m.inset).clip();
        defer cell.end();
        var opts = typography.proseOptions(c, .table, 0);
        if (header) opts.weight = stronger(opts.weight orelse .regular);
        ui.text(c, std.mem.trim(u8, it.next() orelse "", " \t"), opts);
    }
}

test "Workspace Markdown uses projected prose and code fonts while default Markdown stays unchanged" {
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
            }) else renderBlocks(c, model.doc);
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
    try t.expect((try tester.node("Before inline after label.")).content == .text);
    try t.expectEqual(tester.ctx.theme.font_size, (try tester.node("fenced")).content.text.style.size);
}
