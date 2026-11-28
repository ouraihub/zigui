//! Native read-only preview. Links are displayed, never opened or fetched by rendering.
const std = @import("std");
const ui = @import("zigui_ui");
const markdown = @import("zigui_markdown");

/// Draws one local document from a host-owned parser snapshot.
pub fn render(c: *ui.Context, key: []const u8, doc: *const markdown.Document, height: f32) void {
    // The host can replace the selected path after the frame; retain the key in frame memory.
    c.key(c.alloc().dupe(u8, key) catch @panic("Markdown preview: out of memory"));
    const outer = ui.div(c).wFull().itemsCenter();
    defer outer.end();
    const page = ui.div(c).wFull().maxW(736);
    defer page.end();
    const area = ui.scrollArea(c, "markdown-document", height);
    defer area.end();
    const list = ui.div(c).wFull().gap(c.theme.controls.gap);
    defer list.end();
    renderBlocks(c, doc);
}

/// Emits document blocks in the caller's layout. `doc` must outlive the frame.
pub fn renderBlocks(c: *ui.Context, doc: *const markdown.Document) void {
    for (doc.blocks()) |block| {
        c.keyInt(block.text.start);
        renderBlock(c, doc, block);
    }
}

fn renderBlock(c: *ui.Context, doc: *const markdown.Document, block: markdown.Block) void {
    const th = c.theme;
    const m = th.controls;
    const bytes = block.text.slice(doc.source());
    switch (block.kind) {
        .table => table(c, bytes),
        .code => {
            const code = ui.div(c).wFull().p(m.gap).rounded(th.radius).bg(th.surface).scrollX();
            defer code.end();
            ui.text(c, std.mem.trimEnd(u8, bytes, "\r\n"), .{ .mono = true });
        },
        else => {
            const row = ui.div(c).wFull();
            defer row.end();
            const opts: ui.TextOptions = switch (block.kind) {
                .heading => .{
                    .size = th.font_size * (if (block.level == 1) @as(f32, 1.6) else 1.22),
                    .weight = .semibold,
                    .wrap = true,
                },
                .quote => .{ .color = th.muted, .wrap = true },
                else => .{ .wrap = true },
            };
            const prefix: []const u8 = switch (block.kind) {
                .list_item => "• ",
                .quote => "│ ",
                else => "",
            };
            ui.text(c, displayText(c, doc, block, prefix), opts);
        },
    }
}

fn displayText(
    c: *ui.Context,
    doc: *const markdown.Document,
    block: markdown.Block,
    prefix: []const u8,
) []const u8 {
    var items = doc.inlines(block);
    var next = items.next();
    if (next == null and prefix.len == 0) return block.text.slice(doc.source());
    const source = doc.source();
    // Labels and code contents take no more space than their original Markdown.
    const buf = c.alloc().alloc(u8, prefix.len + block.text.end - block.text.start) catch
        @panic("Markdown preview: out of memory");
    @memcpy(buf[0..prefix.len], prefix);
    var written = prefix.len;
    var from = block.text.start;
    while (next) |span| : (next = items.next()) {
        if (span.source.start < from or span.source.end > block.text.end) break;
        const before = source[from..span.source.start];
        const label = span.text.slice(source);
        @memcpy(buf[written..][0..before.len], before);
        written += before.len;
        @memcpy(buf[written..][0..label.len], label);
        written += label.len;
        from = span.source.end;
    }
    const tail = source[from..block.text.end];
    @memcpy(buf[written..][0..tail.len], tail);
    return buf[0 .. written + tail.len];
}

fn cells(line: []const u8) std.mem.SplitIterator(u8, .scalar) {
    var content = std.mem.trim(u8, line, " \t\r");
    if (std.mem.startsWith(u8, content, "|")) content = content[1..];
    if (std.mem.endsWith(u8, content, "|")) content = content[0 .. content.len - 1];
    return std.mem.splitScalar(u8, content, '|');
}

fn table(c: *ui.Context, bytes: []const u8) void {
    const th = c.theme;
    const m = th.controls;
    const box = ui.div(c).wFull().border(th.border, m.stroke).clip();
    defer box.end();
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    const header = lines.next() orelse return;
    var headings = cells(header);
    var columns: usize = 0;
    while (headings.next() != null) columns += 1;
    tableRow(c, header, columns, true);
    _ = lines.next(); // the Markdown delimiter is not a visible row
    while (lines.next()) |line| {
        ui.divider(c);
        tableRow(c, line, columns, false);
    }
}

fn tableRow(c: *ui.Context, line: []const u8, columns: usize, header: bool) void {
    const th = c.theme;
    const m = th.controls;
    const row = ui.div(c).row().wFull();
    defer row.end();
    if (header) _ = row.bg(th.surface);
    var it = cells(line);
    for (0..columns) |_| {
        const cell = ui.div(c).w(0).grow(1).px(m.gap).py(m.inset).clip();
        defer cell.end();
        ui.text(c, std.mem.trim(u8, it.next() orelse "", " \t"), .{
            .weight = if (header) .semibold else .regular,
            .wrap = true,
        });
    }
}
