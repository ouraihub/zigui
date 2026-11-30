//! Text-field geometry and paint. Offsets are UTF-8 code point boundaries.
const std = @import("std");
const types = @import("types.zig");
const context = @import("context.zig");
const txt = @import("text.zig");
const canvas = @import("canvas.zig").canvas;
const Range = @import("edit_buffer.zig").Range;
const Preedit = @import("input.zig").Preedit;
const bullet = "•";

pub const Metrics = struct {
    text: txt.TextSystem,
    style: txt.TextStyle,

    pub fn lineHeight(m: Metrics) f32 {
        return @max(1, m.text.lineHeight(m.style));
    }

    pub fn width(m: Metrics, s: []const u8, password: bool) f32 {
        if (!password) return m.text.width(s, m.style);
        return @as(f32, @floatFromInt(count(s))) * m.text.width(bullet, m.style);
    }

    pub fn offsetAt(m: Metrics, s: []const u8, x: f32, password: bool) usize {
        if (!(x > 0)) return 0;
        if (password) {
            const step = m.width(bullet, false);
            if (!(step > 0)) return 0;
            var i: usize = 0;
            var n: f32 = @round(x / step);
            while (i < s.len and n > 0) : (n -= 1) i = next(s, i);
            return i;
        }
        var lo: usize = 0;
        var hi: usize = s.len;
        while (hi - lo > 1) {
            var mid = lo + (hi - lo) / 2;
            while (mid > lo and s[mid] & 0xc0 == 0x80) mid -= 1;
            if (mid == lo) mid = next(s, lo);
            if (mid == hi) break;
            if (m.width(s[0..mid], false) < x) lo = mid else hi = mid;
        }
        return if (x - m.width(s[0..lo], false) < m.width(s[0..hi], false) - x) lo else hi;
    }
};

pub fn prev(s: []const u8, at: usize) usize {
    var i = at -| 1;
    while (i > 0 and s[i] & 0xc0 == 0x80) i -= 1;
    return i;
}

pub fn next(s: []const u8, at: usize) usize {
    var i = @min(at + 1, s.len);
    while (i < s.len and s[i] & 0xc0 == 0x80) i += 1;
    return i;
}

/// Editable lines retain trailing whitespace omitted by the display line breaker.
pub const Lines = struct {
    text: []const u8,
    rows: []const txt.Line,

    pub fn init(c: *context.Context, m: Metrics, str: []const u8, multi: bool, wrap: bool, w: f32) Lines {
        if (multi and wrap) {
            var style = m.style;
            style.wrap = true;
            const rows = m.text.wrap(c.alloc(), str, style, @max(1, w)) catch context.oom();
            if (rows.len != 0) {
                if (std.mem.endsWith(u8, str, "\n") and rows[rows.len - 1].start != str.len) {
                    const extended = c.alloc().alloc(txt.Line, rows.len + 1) catch context.oom();
                    @memcpy(extended[0..rows.len], rows);
                    extended[rows.len] = .{ .start = @intCast(str.len), .end = @intCast(str.len), .width = 0 };
                    return .{ .text = str, .rows = extended };
                }
                return .{ .text = str, .rows = rows };
            }
        }
        const rows = c.alloc().alloc(txt.Line, if (multi) 1 + std.mem.count(u8, str, "\n") else 1) catch context.oom();
        var start: usize = 0;
        for (rows) |*row| {
            const end = if (multi) std.mem.indexOfScalarPos(u8, str, start, '\n') orelse str.len else str.len;
            row.* = .{ .start = @intCast(start), .end = @intCast(end), .width = 0 };
            start = end + 1;
        }
        return .{ .text = str, .rows = rows };
    }

    pub fn range(l: Lines, row: usize) Range {
        const start = l.rows[row].start;
        const end = if (row + 1 < l.rows.len) l.rows[row + 1].start else l.text.len;
        const content_end = if (row + 1 < l.rows.len and end > start and l.text[end - 1] == '\n')
            end - 1
        else
            end;
        return .{ .start = start, .end = content_end };
    }

    pub fn index(l: Lines, caret: usize, upstream: bool) usize {
        var lo: usize = 0;
        var hi = l.rows.len;
        while (hi - lo > 1) {
            const mid = lo + (hi - lo) / 2;
            if (l.rows[mid].start <= caret) lo = mid else hi = mid;
        }
        return if (upstream and lo > 0 and l.range(lo - 1).end == caret) lo - 1 else lo;
    }

    pub fn hit(l: Lines, m: Metrics, row: usize, x: f32, password: bool) Caret {
        const r = l.range(row);
        const at = r.start + m.offsetAt(l.text[r.start..r.end], x, password);
        return .{ .at = at, .upstream = row + 1 < l.rows.len and at == l.rows[row + 1].start };
    }
};

pub const Caret = struct { at: usize, upstream: bool = false };

pub const View = struct {
    value: []const u8,
    caret: Caret,
    selection: Range,
    preedit: ?Preedit,
    password: bool,
    multiline: bool,
};

pub const Display = struct {
    text: []const u8,
    caret: Caret,
    selection: Range,
    mark: ?Range,
};

pub fn display(c: *context.Context, view: View) Display {
    const a = c.alloc();
    var str = view.value;
    var caret = view.caret;
    var selection = view.selection;
    var mark: ?Range = null;
    if (view.password) {
        // Only masked bytes are placed in the frame arena or sent to the text system.
        const buf = a.alloc(u8, count(str) * bullet.len) catch context.oom();
        var off: usize = 0;
        while (off < buf.len) : (off += bullet.len) @memcpy(buf[off..][0..bullet.len], bullet);
        caret.at = count(str[0..caret.at]) * bullet.len;
        selection = .{
            .start = count(str[0..selection.start]) * bullet.len,
            .end = count(str[0..selection.end]) * bullet.len,
        };
        str = buf;
    } else if (view.preedit) |p| {
        const start = selection.start;
        str = std.mem.concat(a, u8, &.{ str[0..start], p.text, str[selection.end..] }) catch
            context.oom();
        caret = .{ .at = start + @min(p.caret, p.text.len) };
        mark = .{ .start = start, .end = start + p.text.len };
        selection = .{ .start = caret.at, .end = caret.at };
    } else {
        // Later controls may change the caller-owned buffer during this build.
        str = a.dupe(u8, str) catch context.oom();
    }
    if (!view.multiline and std.mem.indexOfAny(u8, str, "\r\n") != null) {
        const flat = a.dupe(u8, str) catch context.oom();
        for (flat) |*ch| if (ch.* == '\r' or ch.* == '\n') {
            ch.* = ' ';
        };
        str = flat;
    }
    return .{ .text = str, .caret = caret, .selection = selection, .mark = mark };
}

pub fn draw(c: *context.Context, m: Metrics, lines: Lines, d: Display, focused: bool, viewport: types.Size, scroll: *types.Point) types.Point {
    const str = lines.text;
    const selection = d.selection;
    const h = m.lineHeight();
    const stroke = c.theme.controls.stroke;
    const row = lines.index(d.caret.at, d.caret.upstream);
    const line = lines.range(row);
    const column = m.width(str[line.start..@min(line.end, d.caret.at)], false);
    const top_of_caret = @as(f32, @floatFromInt(row)) * h;
    const x = reveal(scroll.x, column, @max(0, viewport.w - stroke));
    const y = reveal(scroll.y, top_of_caret, @max(0, viewport.h - h));
    scroll.* = .{ .x = x, .y = y };
    const pos: types.Point = .{ .x = column - x, .y = top_of_caret - y };
    const cv = canvas(c, .{
        .width = .{ .px = viewport.w },
        .height = .{ .px = viewport.h },
    });
    const first: usize = @intFromFloat(@floor(y / h));
    var row_index = first;
    var top = @as(f32, @floatFromInt(first)) * h - y;
    while (row_index < lines.rows.len and top < viewport.h) : ({
        row_index += 1;
        top += h;
    }) {
        const line_range = lines.range(row_index);
        const start, const end = .{ line_range.start, line_range.end };
        if (top + h > 0) {
            const text = str[start..end];
            if (focused and selection.start != selection.end and
                selection.start <= end and selection.end > start)
            {
                const left = m.width(text[0 .. @max(start, selection.start) - start], false);
                const right = m.width(text[0 .. @min(end, selection.end) - start], false);
                const tail: f32 = if (selection.end > end and end < str.len and str[end] == '\n') h / 3 else 0;
                const color = c.theme.focus;
                cv.rect(.{ .x = left - x, .y = top, .w = right - left + tail, .h = h }, color, 0);
            }
            cv.text(.{ .x = -x, .y = top }, text, m.style, c.theme.text);
            if (d.mark) |r| if (r.start < end and r.end > start) {
                const left = m.width(text[0 .. @max(start, r.start) - start], false);
                const right = m.width(text[0 .. @min(end, r.end) - start], false);
                cv.rect(.{ .x = left - x, .y = top + h - stroke, .w = right - left, .h = stroke }, c.theme.accent, 0);
            };
        }
    }
    if (focused) cv.rect(.{ .x = pos.x, .y = pos.y, .w = stroke, .h = h }, c.theme.accent, 0);
    return pos;
}

fn reveal(offset: f32, at: f32, room: f32) f32 {
    return std.math.clamp(offset, @max(0, at - room), at);
}

fn count(s: []const u8) usize {
    var n: usize = 0;
    for (s) |b| n += @intFromBool(b & 0xc0 != 0x80);
    return n;
}
