//! Fixed-cell rendering of a borrowed VT screen.
const std = @import("std");
const ui = @import("zigui_ui");
const vt = @import("autocode_terminal_contract");

pub const Metrics = struct {
    cell_w: f32,
    cell_h: f32,
    pad: f32,

    pub fn size(m: Metrics, width: f32, height: f32) vt.Size {
        return .{
            .cols = count(width, m.pad, m.cell_w, vt.max_cols),
            .rows = count(height, m.pad, m.cell_h, vt.max_rows),
        };
    }

    fn count(extent: f32, pad: f32, advance: f32, limit: f32) u16 {
        return @intFromFloat(std.math.clamp(@floor((extent - 2 * pad) / advance), 1, limit));
    }

    fn point(m: Metrics, row: usize, col: usize) ui.Point {
        return .{
            .x = m.pad + @as(f32, @floatFromInt(col)) * m.cell_w,
            .y = m.pad + @as(f32, @floatFromInt(row)) * m.cell_h,
        };
    }
};

pub fn draw(c: *ui.Context, node: u32, screen: vt.Screen, style: ui.text_system.TextStyle, m: Metrics, focused: bool) void {
    const cols: usize = screen.size.cols;
    const rows: usize = screen.size.rows;
    if (cols == 0 or screen.cells.len < rows * cols) return;
    const cv = ui.canvas(c, .{ .width = .fill, .height = .fill });
    const foreground = c.theme.text;
    const background = c.theme.content_background orelse c.theme.background;
    for (0..rows) |row| {
        const cells = screen.cells[row * cols ..][0..cols];
        const runes = c.alloc().alloc(u8, cols * 24) catch @panic("terminal row: out of memory");
        var used: usize = 0;
        var col: usize = 0;
        while (col < cols) {
            const bg = colors(cells[col], foreground, background)[1];
            var end = col + 1;
            while (end < cols and std.meta.eql(bg, colors(cells[end], foreground, background)[1])) : (end += 1) {}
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
            const fg = colors(cell, foreground, background)[0];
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
    if (focused) {
        c.reportCaret(node, .{ .x = p.x, .y = p.y, .w = 1, .h = m.cell_h });
        const caret: ui.Rect = switch (cursor.shape) {
            .block => .{ .x = p.x, .y = p.y, .w = m.cell_w, .h = m.cell_h },
            .bar => .{ .x = p.x, .y = p.y, .w = 2, .h = m.cell_h },
            .underline => .{ .x = p.x, .y = p.y + m.cell_h - 2, .w = m.cell_w, .h = 2 },
        };
        cv.rect(caret, foreground.withAlpha(if (cursor.shape == .block) 0.45 else 1), 0);
        if (c.preedit(c.focus)) |marked| {
            cv.text(p, marked.text, style, foreground);
            cv.rect(.{ .x = p.x, .y = p.y + m.cell_h - 1, .w = c.text.width(marked.text, style), .h = 1 }, c.theme.accent, 0);
        }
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
