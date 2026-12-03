//! Fixed-cell rendering of a borrowed VT screen.
const std = @import("std");
const ui = @import("zigui_ui");
const vt = @import("autocode_terminal_contract");
const blocks = @import("terminal_blocks.zig");
const ink = @import("terminal_ink.zig");

pub const Metrics = struct {
    cell_w: f32,
    cell_h: f32,
    pad: f32,

    pub fn withLineHeight(m: Metrics, line_height: f32) Metrics {
        return .{ .cell_w = m.cell_w, .cell_h = @max(1, line_height), .pad = m.pad };
    }
    pub fn size(m: Metrics, width: f32, height: f32) vt.Size {
        return .{
            .cols = count(width, m.pad, m.cell_w, vt.max_cols),
            .rows = count(height, m.pad, m.cell_h, vt.max_rows),
        };
    }

    fn count(extent: f32, pad: f32, advance: f32, limit: f32) u16 {
        return @intFromFloat(std.math.clamp(@floor((extent - 2 * pad) / advance), 1, limit));
    }

    pub fn point(m: Metrics, row: usize, col: usize) ui.Point {
        return .{
            .x = m.pad + @as(f32, @floatFromInt(col)) * m.cell_w,
            .y = m.pad + @as(f32, @floatFromInt(row)) * m.cell_h,
        };
    }
};

pub const Selection = struct { start: usize, end: usize };
pub const DrawOptions = struct {
    selection: ?Selection = null,
    cursor_on: bool = true,
    minimum_contrast: f32 = 0,
};

pub fn draw(c: *ui.Context, node: u32, screen: vt.Screen, style: ui.text_system.TextStyle, m: Metrics, focused: bool, options: DrawOptions) void {
    const cols: usize = screen.size.cols;
    const rows: usize = screen.size.rows;
    if (cols == 0 or screen.cells.len < rows * cols) return;
    const cv = ui.canvas(c, .{ .width = .fill, .height = .fill });
    const foreground = c.theme.text;
    const background = c.theme.content_background orelse c.theme.background;
    const selection = options.selection;
    const text_offset = (m.cell_h - c.text.lineHeight(style)) / 2;
    var contrast: ink.Cache = .{};
    for (0..rows) |row| {
        const cells = screen.cells[row * cols ..][0..cols];
        var col: usize = 0;
        while (col < cols) {
            const flat = row * cols + col;
            const selected = if (selection) |s| flat >= @min(s.start, s.end) and flat <= @max(s.start, s.end) else false;
            const base = colors(cells[col], foreground, background)[1];
            const bg = if (selected) c.theme.accent.withAlpha(0.35) else base;
            var end = col + 1;
            while (end < cols) : (end += 1) {
                const eflat = row * cols + end;
                const es = if (selection) |s| eflat >= @min(s.start, s.end) and eflat <= @max(s.start, s.end) else false;
                const eb = if (es) c.theme.accent.withAlpha(0.35) else colors(cells[end], foreground, background)[1];
                if (!std.meta.eql(bg, eb)) break;
            }
            if (!std.meta.eql(bg, background)) {
                const p = m.point(row, col);
                cv.rect(.{ .x = p.x, .y = p.y, .w = m.cell_w * @as(f32, @floatFromInt(end - col)), .h = m.cell_h }, bg, 0);
            }
            col = end;
        }
        textRow(c, cv, cells, row, style, m, text_offset, foreground, background, options, &contrast);
    }
    const cursor = screen.cursor orelse return;
    if (screen.scrolled or cursor.row >= rows or cursor.col >= cols) return;
    const p = m.point(cursor.row, cursor.col);
    if (focused) c.reportCaret(node, .{ .x = p.x, .y = p.y, .w = 1, .h = m.cell_h });
    if (!focused or options.cursor_on) {
        const cell = screen.cells[@as(usize, cursor.row) * cols + cursor.col];
        drawCursor(cv, cursor, cell, p, m, style, foreground, background, text_offset, focused);
    }
    if (focused) if (c.preedit(c.focus)) |marked| {
        cv.text(.{ .x = p.x, .y = p.y + text_offset }, marked.text, style, foreground);
        cv.rect(.{ .x = p.x, .y = p.y + m.cell_h - 1, .w = c.text.width(marked.text, style), .h = 1 }, c.theme.accent, 0);
    };
}

fn textRow(c: *ui.Context, cv: *ui.Canvas, cells: []const vt.Cell, row: usize, style: ui.text_system.TextStyle, m: Metrics, text_offset: f32, foreground: ui.Color, background: ui.Color, options: DrawOptions, contrast: *ink.Cache) void {
    var run: [vt.max_cols]u8 = undefined;
    var len: usize = 0;
    var first: usize = 0;
    var run_color: ui.Color = undefined;
    var run_weight: ui.text_system.Weight = style.weight;
    for (cells, 0..) |cell, col| {
        const cp = cell.chars[0];
        const visible = cell.width != 0 and !cell.conceal;
        const simple = visible and cell.width == 1 and cp >= 0x20 and cp < 0x7f and cell.chars[1] == 0 and !cell.underline and !cell.strike;
        const face = cellStyle(style, cell);
        const selected = if (options.selection) |s| blk: {
            const flat = row * cells.len + col;
            break :blk flat >= @min(s.start, s.end) and flat <= @max(s.start, s.end);
        } else false;
        var pair = colors(cell, foreground, background);
        if (selected) pair[1] = c.theme.accent.withAlpha(0.35);
        const fg = if (visible and (cp > ' ' or cell.underline or cell.strike)) contrast.foreground(cell, pair, options.minimum_contrast) else pair[0];
        if (len != 0 and (!simple or face.weight != run_weight or !std.meta.eql(fg, run_color) or len == run.len)) {
            asciiRun(c, cv, run[0..len], m.point(row, first), m.cell_w, text_offset, style, run_weight, run_color);
            len = 0;
        }
        if (simple) {
            if (len == 0) {
                if (cp == ' ') continue;
                first = col;
                run_color = fg;
                run_weight = face.weight;
            }
            run[len] = @intCast(cp);
            len += 1;
        } else if (visible and (cp > ' ' or cell.underline or cell.strike)) {
            const p = m.point(row, col);
            const span = m.cell_w * @as(f32, @floatFromInt(cell.width));
            drawCell(c, cv, cell, .{ .x = p.x, .y = p.y, .w = span, .h = m.cell_h }, face, fg, text_offset);
            if (cell.underline) cv.rect(.{ .x = p.x, .y = p.y + m.cell_h - 2, .w = span, .h = 1 }, fg, 0);
            if (cell.strike) cv.rect(.{ .x = p.x, .y = p.y + m.cell_h / 2, .w = span, .h = 1 }, fg, 0);
        }
    }
    if (len != 0) asciiRun(c, cv, run[0..len], m.point(row, first), m.cell_w, text_offset, style, run_weight, run_color);
}

fn asciiRun(c: *ui.Context, cv: *ui.Canvas, raw: []const u8, p: ui.Point, advance: f32, text_offset: f32, style: ui.text_system.TextStyle, weight: ui.text_system.Weight, fg: ui.Color) void {
    const text = std.mem.trimEnd(u8, raw, " ");
    const owned = c.alloc().dupe(u8, text) catch @panic("terminal row: out of memory");
    var face = style;
    face.weight = weight;
    const at: ui.Point = .{ .x = p.x, .y = p.y + text_offset };
    // ponytail: batch grid-compatible ASCII runs; keep wide, combining and
    // proportional/fallback text on cell anchors until shaping exposes cluster positions.
    const expected = advance * @as(f32, @floatFromInt(text.len));
    if (text.len == 1 or @abs(c.text.width(text, face) - expected) <= 0.5 / c.scale) {
        cv.text(at, owned, face, fg);
    } else for (owned, 0..) |byte, col| {
        if (byte != ' ') cv.text(.{ .x = at.x + advance * @as(f32, @floatFromInt(col)), .y = at.y }, owned[col..][0..1], face, fg);
    }
}

fn cellStyle(style: ui.text_system.TextStyle, cell: vt.Cell) ui.text_system.TextStyle {
    var face = style;
    if (cell.bold) face.weight = .bold;
    return face;
}

fn drawCell(c: *ui.Context, cv: *ui.Canvas, cell: vt.Cell, rect: ui.Rect, style: ui.text_system.TextStyle, fg: ui.Color, text_offset: f32) void {
    if (cell.chars[0] <= ' ' or cell.conceal or cell.width == 0) return;
    if (blocks.draw(cv, cell.chars[0], rect, fg)) return;
    var bytes: [24]u8 = undefined;
    var len: usize = 0;
    for (cell.chars) |cp| {
        if (cp == 0) break;
        len += std.unicode.utf8Encode(cp, bytes[len..]) catch continue;
    }
    if (len != 0) cv.text(.{ .x = rect.x, .y = rect.y + text_offset }, c.alloc().dupe(u8, bytes[0..len]) catch @panic("terminal cell: out of memory"), style, fg);
}

fn drawCursor(cv: *ui.Canvas, cursor: vt.Cursor, cell: vt.Cell, p: ui.Point, m: Metrics, style: ui.text_system.TextStyle, fg: ui.Color, bg: ui.Color, text_offset: f32, focused: bool) void {
    const width = m.cell_w * @as(f32, @floatFromInt(@max(1, cell.width)));
    switch (if (focused) cursor.shape else .hollow) {
        .block => {
            const rect: ui.Rect = .{ .x = p.x, .y = p.y, .w = width, .h = m.cell_h };
            cv.rect(rect, fg, 0);
            drawCell(cv.c, cv, cell, rect, cellStyle(style, cell), bg, text_offset);
        },
        .bar => cv.rect(.{ .x = p.x, .y = p.y, .w = 2, .h = m.cell_h }, fg, 0),
        .underline => cv.rect(.{ .x = p.x, .y = p.y + m.cell_h - 2, .w = width, .h = 2 }, fg, 0),
        .hollow => {
            cv.rect(.{ .x = p.x, .y = p.y, .w = width, .h = 1 }, fg, 0);
            cv.rect(.{ .x = p.x, .y = p.y + m.cell_h - 1, .w = width, .h = 1 }, fg, 0);
            cv.rect(.{ .x = p.x, .y = p.y + 1, .w = 1, .h = @max(0, m.cell_h - 2) }, fg, 0);
            cv.rect(.{ .x = p.x + width - 1, .y = p.y + 1, .w = 1, .h = @max(0, m.cell_h - 2) }, fg, 0);
        },
    }
}

fn colors(cell: vt.Cell, foreground: ui.Color, background: ui.Color) [2]ui.Color {
    const fg = color(cell.fg, foreground, background);
    const bg = color(cell.bg, foreground, background);
    return if (cell.reverse) .{ bg, fg } else .{ fg, bg };
}

fn color(value: vt.Color, foreground: ui.Color, background: ui.Color) ui.Color {
    return switch (value) {
        .default_foreground => foreground,
        .default_background => background,
        else => .hex(@truncate(@backingInt(value))),
    };
}
