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

    pub fn hit(m: Metrics, s: []const u8, p: types.Point, password: bool, multi: bool) usize {
        var start: usize = 0;
        var rows = @floor(@max(0, p.y) / m.lineHeight());
        while (rows > 0 and multi) : (rows -= 1) {
            const newline = std.mem.indexOfScalarPos(u8, s, start, '\n') orelse break;
            start = newline + 1;
        }
        const end = if (multi) std.mem.indexOfScalarPos(u8, s, start, '\n') orelse s.len else s.len;
        return start + m.offsetAt(s[start..end], p.x, password);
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

pub fn lineAt(s: []const u8, at: usize, multi: bool) Range {
    if (!multi) return .{ .start = 0, .end = s.len };
    const left = if (std.mem.lastIndexOfScalar(u8, s[0..at], '\n')) |i| i + 1 else 0;
    return .{ .start = left, .end = std.mem.indexOfScalarPos(u8, s, at, '\n') orelse s.len };
}

const View = struct {
    value: []const u8,
    caret: usize,
    selection: Range,
    preedit: ?Preedit,
    password: bool,
    multiline: bool,
    focused: bool,
    viewport: types.Size,
};

pub fn draw(c: *context.Context, m: Metrics, view: View, scroll: *types.Point) types.Point {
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
        caret = count(str[0..caret]) * bullet.len;
        selection = .{
            .start = count(str[0..selection.start]) * bullet.len,
            .end = count(str[0..selection.end]) * bullet.len,
        };
        str = buf;
    } else if (view.preedit) |p| {
        const start = selection.start;
        str = std.mem.concat(a, u8, &.{ str[0..start], p.text, str[selection.end..] }) catch
            context.oom();
        caret = start + @min(p.caret, p.text.len);
        mark = .{ .start = start, .end = start + p.text.len };
        selection = .{ .start = caret, .end = caret };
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
    const h = m.lineHeight();
    const stroke = c.theme.controls.stroke;
    const line = lineAt(str, caret, view.multiline);
    const column = m.width(str[line.start..caret], false);
    const row: f32 = if (view.multiline) @floatFromInt(std.mem.count(u8, str[0..line.start], "\n")) else 0;
    const x = reveal(scroll.x, column, @max(0, view.viewport.w - stroke));
    const y = reveal(scroll.y, row * h, @max(0, view.viewport.h - h));
    scroll.* = .{ .x = x, .y = y };
    const pos: types.Point = .{ .x = column - x, .y = row * h - y };
    const cv = canvas(c, .{
        .width = .{ .px = view.viewport.w },
        .height = .{ .px = view.viewport.h },
    });
    var start: usize = 0;
    var top = -y;
    while (top < view.viewport.h) : (top += h) {
        const end = if (view.multiline)
            std.mem.indexOfScalarPos(u8, str, start, '\n') orelse str.len
        else
            str.len;
        if (top + h > 0) {
            const text = str[start..end];
            if (view.focused and selection.start != selection.end and
                selection.start <= end and selection.end > start)
            {
                const left = m.width(text[0 .. @max(start, selection.start) - start], false);
                const right = m.width(text[0 .. @min(end, selection.end) - start], false);
                const tail: f32 = if (selection.end > end and end < str.len) h / 3 else 0;
                const color = c.theme.focus;
                cv.rect(.{ .x = left - x, .y = top, .w = right - left + tail, .h = h }, color, 0);
            }
            cv.text(.{ .x = -x, .y = top }, text, m.style, c.theme.text);
            if (mark) |r| if (r.start < end and r.end > start) {
                const left = m.width(text[0 .. @max(start, r.start) - start], false);
                const right = m.width(text[0 .. @min(end, r.end) - start], false);
                cv.rect(.{ .x = left - x, .y = top + h - stroke, .w = right - left, .h = stroke }, c.theme.accent, 0);
            };
        }
        if (end == str.len) break;
        start = end + 1;
    }
    if (view.focused) cv.rect(.{ .x = pos.x, .y = pos.y, .w = stroke, .h = h }, c.theme.accent, 0);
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
