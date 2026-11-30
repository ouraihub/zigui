//! Fixed-cell rendering of a borrowed VT screen.
const std = @import("std");
const ui = @import("zigui_ui");
const vt = @import("autocode_terminal_contract");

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
    for (0..rows) |row| {
        const cells = screen.cells[row * cols ..][0..cols];
        const runes = c.alloc().alloc(u8, cols * 24) catch @panic("terminal row: out of memory");
        var used: usize = 0;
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
        for (cells, 0..) |cell, i| {
            if (cell.width == 0 or cell.conceal) continue;
            const start = used;
            for (cell.chars) |cp| {
                if (cp == 0) break;
                used += std.unicode.utf8Encode(cp, runes[used..]) catch continue;
            }
            const text = runes[start..used];
            const p = m.point(row, i);
            const flat = row * cols + i;
            const selected = if (selection) |s| flat >= @min(s.start, s.end) and flat <= @max(s.start, s.end) else false;
            const bg = if (selected) c.theme.accent.withAlpha(0.35) else colors(cell, foreground, background)[1];
            const fg = ensureContrast(colors(cell, foreground, background)[0], bg, options.minimum_contrast);
            if (text.len > 0 and !std.mem.eql(u8, text, " ")) {
                var face = style;
                if (cell.bold) face.weight = .bold;
                cv.text(p, text, face, fg);
            }
            const span = m.cell_w * @as(f32, @floatFromInt(cell.width));
            if (cell.underline) cv.rect(.{ .x = p.x, .y = p.y + m.cell_h - 2, .w = span, .h = 1 }, fg, 0);
            if (cell.strike) cv.rect(.{ .x = p.x, .y = p.y + m.cell_h / 2, .w = span, .h = 1 }, fg, 0);
        }
    }
    const cursor = screen.cursor orelse return;
    if (screen.scrolled or cursor.row >= rows or cursor.col >= cols) return;
    const p = m.point(cursor.row, cursor.col);
    if (focused) c.reportCaret(node, .{ .x = p.x, .y = p.y, .w = 1, .h = m.cell_h });
    if (!focused or !options.cursor_on) {
        if (focused) if (c.preedit(c.focus)) |marked| {
            cv.text(p, marked.text, style, foreground);
            cv.rect(.{ .x = p.x, .y = p.y + m.cell_h - 1, .w = c.text.width(marked.text, style), .h = 1 }, c.theme.accent, 0);
        };
        return;
    }
    const caret: ui.Rect = switch (cursor.shape) {
        .block => .{ .x = p.x, .y = p.y, .w = m.cell_w, .h = m.cell_h },
        .bar => .{ .x = p.x, .y = p.y, .w = 2, .h = m.cell_h },
        .underline => .{ .x = p.x, .y = p.y + m.cell_h - 2, .w = m.cell_w, .h = 2 },
        .hollow => .{ .x = p.x, .y = p.y, .w = m.cell_w, .h = m.cell_h },
    };
    if (cursor.shape == .hollow) {
        cv.rect(.{ .x = caret.x, .y = caret.y, .w = caret.w, .h = 1 }, foreground, 0);
        cv.rect(.{ .x = caret.x, .y = caret.y + caret.h - 1, .w = caret.w, .h = 1 }, foreground, 0);
        cv.rect(.{ .x = caret.x, .y = caret.y, .w = 1, .h = caret.h }, foreground, 0);
        cv.rect(.{ .x = caret.x + caret.w - 1, .y = caret.y, .w = 1, .h = caret.h }, foreground, 0);
    } else cv.rect(caret, foreground.withAlpha(if (cursor.shape == .block) 0.45 else 1), 0);
    if (c.preedit(c.focus)) |marked| {
        cv.text(p, marked.text, style, foreground);
        cv.rect(.{ .x = p.x, .y = p.y + m.cell_h - 1, .w = c.text.width(marked.text, style), .h = 1 }, c.theme.accent, 0);
    }
}

fn luminance(c: ui.Color) f32 {
    const linear = struct {
        fn f(v: f32) f32 {
            return if (v <= 0.04045) v / 12.92 else std.math.pow(f32, (v + 0.055) / 1.055, 2.4);
        }
    };
    return 0.2126 * linear.f(c.r) + 0.7152 * linear.f(c.g) + 0.0722 * linear.f(c.b);
}

fn apca(fg: ui.Color, bg: ui.Color) f32 {
    const y1 = luminance(fg);
    const y2 = luminance(bg);
    const norm = if (y2 > y1) (std.math.pow(f32, y2, 0.56) - std.math.pow(f32, y1, 0.57)) * 1.14 else (std.math.pow(f32, y2, 0.65) - std.math.pow(f32, y1, 0.62)) * 1.14;
    return @abs(norm) * 100;
}

fn ensureContrast(fg: ui.Color, bg: ui.Color, minimum: f32) ui.Color {
    const target = std.math.clamp(minimum, 0, 106);
    if (target == 0 or apca(fg, bg) >= target) return fg;
    return if (apca(ui.Color.white, bg) >= apca(ui.Color.black, bg)) ui.Color.white else ui.Color.black;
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
