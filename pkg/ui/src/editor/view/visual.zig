//! Text-field geometry and paint. Committed multiline editing uses grapheme boundaries.
const std = @import("std");
const types = @import("../../core/types.zig");
const context = @import("../../frame/context.zig");
const txt = @import("../../text/system.zig");
const canvas = @import("../../frame/canvas.zig").canvas;
const Range = @import("../../text/edit_buffer.zig").Range;
const Preedit = @import("../../core/input.zig").Preedit;
const grapheme = @import("../../text/grapheme.zig");
const Appearance = @import("appearance.zig").Appearance;
const decorations = @import("decorations.zig");
const contrast = @import("../../core/contrast.zig");
const Color = types.Color;
const Canvas = @import("../../frame/canvas.zig").Canvas;
const bullet = "•";

pub const Metrics = struct {
    text: txt.TextSystem,
    style: txt.TextStyle,
    line_height: ?f32 = null,
    clusters: bool = false,

    pub fn lineHeight(m: Metrics) f32 {
        if (m.line_height) |multiple| if (std.math.isFinite(multiple) and multiple > 0) return @max(1, m.style.size * multiple);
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
        const at = if (x - m.width(s[0..lo], false) < m.width(s[0..hi], false) - x) lo else hi;
        if (!m.clusters) return at;
        const start = grapheme.floor(s, at);
        if (start == at) return at;
        const end = grapheme.next(s, start);
        return if (x - m.width(s[0..start], false) < m.width(s[0..end], false) - x) start else end;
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
    explicit_ends: bool = false,

    pub fn init(c: *context.Context, m: Metrics, str: []const u8, multi: bool, wrap: bool, w: f32) Lines {
        if (multi and wrap) {
            var style = m.style;
            style.wrap = true;
            const wrapped = m.text.wrap(c.alloc(), str, style, @max(1, w)) catch context.oom();
            if (wrapped.len != 0) {
                const rows = c.alloc().alloc(txt.Line, wrapped.len + 1) catch context.oom();
                var len: usize = 0;
                for (wrapped) |r| {
                    // Use the preceding visual boundary as a known restart in long Unicode lines.
                    const base = if (len == 0) 0 else rows[len - 1].start;
                    const start = if (r.start <= base) base else if (m.clusters) base + grapheme.ceil(str[base..], r.start - base) else r.start;
                    if (len != 0 and start == rows[len - 1].start) continue;
                    if (start == str.len and len != 0 and !std.mem.endsWith(u8, str, "\n")) break;
                    rows[len] = .{ .start = @intCast(start), .end = 0, .width = 0 };
                    len += 1;
                }
                if (std.mem.endsWith(u8, str, "\n") and rows[len - 1].start != str.len) {
                    rows[len] = .{ .start = @intCast(str.len), .end = 0, .width = 0 };
                    len += 1;
                }
                return .{ .text = str, .rows = rows[0..len] };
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
        if (l.explicit_ends) return .{ .start = start, .end = l.rows[row].end };
        const end = if (row + 1 < l.rows.len) l.rows[row + 1].start else l.text.len;
        const content_end = if (end > start and l.text[end - 1] == '\n')
            (if (end > start + 1 and l.text[end - 2] == '\r') end - 2 else end - 1)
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

/// Hit-test only visible text, not the trailing area of the editor row.
pub fn pointerOffset(m: Metrics, lines: Lines, pointer: types.Point, viewport: types.Size, scroll: types.Point) ?usize {
    const bounds: types.Rect = .{ .w = viewport.w, .h = viewport.h };
    if (!bounds.contains(pointer)) return null;
    const row: usize = @intFromFloat(@floor((pointer.y + scroll.y) / m.lineHeight()));
    if (row >= lines.rows.len) return null;
    const r = lines.range(row);
    const text = lines.text[r.start..r.end];
    const x = pointer.x + scroll.x;
    if (x >= m.width(text, false)) return null;
    const at = m.offsetAt(text, x, false);
    if (at != 0 and x < m.width(text[0..at], false)) return r.start + grapheme.floor(text, at - 1);
    return r.start + at;
}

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

pub const Secondary = struct { caret: Caret, selection: Range };

pub const Motion = struct {
    target: types.Point = .{},
    from: types.Point = .{},
    moved_at: u64 = 0,
    blink_epoch: u64 = 0,
    frame: ?u64 = null,
    blinking: bool = false,

    fn position(s: Motion, now: u64) types.Point {
        const t = @as(f32, @floatFromInt(@min(now -| s.moved_at, 100))) / 100;
        const ease = 1 - (1 - t) * (1 - t) * (1 - t);
        return .{ .x = s.from.x + (s.target.x - s.from.x) * ease, .y = s.from.y + (s.target.y - s.from.y) * ease };
    }
};

pub const Paint = struct {
    focused: bool,
    viewport: types.Size,
    background: Color,
    appearance: Appearance,
    secondary: []const Secondary,
    motion: *Motion,
    reset_blink: bool,
    manual_scroll: bool = false,
    navigation_highlight: ?Range = null,
    ornaments: decorations.Options = .{},
};

const CursorBox = struct { row: usize, point: types.Point, advance: f32, has_text: bool };

fn cursorBox(m: Metrics, lines: Lines, cursor: Caret, shape: Appearance.CursorShape) CursorBox {
    const row = lines.index(cursor.at, cursor.upstream);
    const line = lines.range(row);
    const caret = std.math.clamp(cursor.at, line.start, line.end);
    const has_text = caret < line.end;
    const x = m.width(lines.text[line.start..caret], false);
    const advance = if (shape == .bar) 0 else if (has_text) blk: {
        const end = if (m.clusters) grapheme.ceil(lines.text, next(lines.text, caret)) else next(lines.text, caret);
        break :blk m.width(lines.text[line.start..@min(end, line.end)], false) - x;
    } else m.width(" ", false);
    return .{ .row = row, .point = .{ .x = x, .y = @as(f32, @floatFromInt(row)) * m.lineHeight() }, .advance = advance, .has_text = has_text };
}

pub fn draw(c: *context.Context, m: Metrics, lines: Lines, d: Display, p: Paint, scroll: *types.Point) types.Point {
    const a = p.appearance;
    const viewport = p.viewport;
    const str = lines.text;
    const h = m.lineHeight();
    const stroke = c.theme.controls.stroke;
    const shape = if (d.mark == null) a.cursor_shape else .bar;
    const primary = cursorBox(m, lines, d.caret, shape);
    const x = if (p.manual_scroll) scroll.x else reveal(scroll.x, primary.point.x, @max(0, viewport.w - @min(viewport.w, @max(stroke, primary.advance))));
    const y = if (p.manual_scroll) scroll.y else reveal(scroll.y, primary.point.y, @max(0, viewport.h - h));
    scroll.* = .{ .x = x, .y = y };
    const pos: types.Point = .{ .x = primary.point.x - x, .y = primary.point.y - y };
    const cv = canvas(c, .{ .width = .{ .px = viewport.w }, .height = .{ .px = viewport.h } });
    const first = @min(lines.rows.len, @as(usize, @intFromFloat(@floor(y / h))));
    const last = @min(lines.rows.len, @as(usize, @intFromFloat(@ceil((y + viewport.h) / h))));
    const focus = p.focused and c.window_active;
    const line_mode = if (focus) a.current_line_highlight else .none;
    const active_indent = if (focus and p.ornaments.indent != null) decorations.activeIndent(m, str, d.caret.at) else -1;
    const line_fill = if (line_mode != .none) contrastFill(c.theme.text, over(c.theme.focus.withAlpha(0.16), p.background), a.minimum_contrast_for_highlights) else p.background;
    if (line_mode != .none) {
        var positions: [@import("../../text/edit_buffer.zig").max_cursors]usize = undefined;
        positions[0] = primary.row;
        for (p.secondary, positions[1..][0..p.secondary.len]) |cur, *r| r.* = lines.index(cur.caret.at, cur.caret.upstream);
        for (positions[0 .. p.secondary.len + 1], 0..) |r, i| {
            if (r < first or r >= last or std.mem.indexOfScalar(usize, positions[0..i], r) != null) continue;
            const top = @as(f32, @floatFromInt(r)) * h - y;
            if (line_mode == .line or line_mode == .all) cv.rect(.{ .y = top, .w = viewport.w, .h = h }, line_fill, 0);
            if (line_mode == .gutter or line_mode == .all) cv.rect(.{ .y = top, .w = 2 * stroke, .h = h }, c.theme.accent, 0);
        }
    }
    if (a.show_wrap_guides and a.wrap_guides.len != 0) {
        const advance = m.width(" ", false);
        for (a.wrap_guides) |column| {
            const guide_x = @as(f32, @floatFromInt(column)) * advance - x;
            if (column != 0 and guide_x >= 0 and guide_x < viewport.w)
                cv.rect(.{ .x = guide_x, .w = stroke, .h = viewport.h }, c.theme.border, 0);
        }
    }
    if (p.ornaments.indent != null) for (first..last) |row| {
        const r = lines.range(row);
        decorations.guides(cv, m, str[r.start..r.end], .{
            .x = x,
            .y = @as(f32, @floatFromInt(row)) * h - y,
            .width = viewport.w,
            .height = h,
            .range = r,
            .logical_start = r.start == 0 or str[r.start - 1] == '\n',
        }, p.ornaments, active_indent);
    };
    if (p.navigation_highlight) |range|
        highlight(cv, m, lines, range, first, last, scroll.*, c.theme.accent.withAlpha(0.32), 0);
    if (p.focused and first < last) {
        const radius = if (a.rounded_selection) @min(c.theme.radius, h / 4) else 0;
        if (focus and a.selection_highlight and d.mark == null and d.selection.start != d.selection.end)
            occurrences(cv, m, lines, d.selection, p.secondary, first, last, scroll.*, contrastFill(c.theme.text, over(c.theme.focus.withAlpha(0.32), p.background), a.minimum_contrast_for_highlights), radius);
        if (focus and d.mark == null) if (p.ornaments.document_highlights) |matches| {
            if (matches.caret == d.caret.at) {
                const color = contrastFill(c.theme.text, over(c.theme.accent.withAlpha(0.22), p.background), a.minimum_contrast_for_highlights);
                for (matches.ranges) |r| highlight(cv, m, lines, r, first, last, scroll.*, color, radius);
            }
        };
        const has_selection = d.selection.start != d.selection.end or blk: {
            for (p.secondary) |cur| if (cur.selection.start != cur.selection.end) break :blk true;
            break :blk false;
        };
        const selection_color = if (has_selection and a.minimum_contrast_for_highlights > 0)
            contrastFill(c.theme.text, over(c.theme.focus, p.background), a.minimum_contrast_for_highlights)
        else
            c.theme.focus;
        highlight(cv, m, lines, d.selection, first, last, scroll.*, selection_color, radius);
        for (p.secondary) |cur| highlight(cv, m, lines, cur.selection, first, last, scroll.*, selection_color, radius);
    }
    const text_top = if (m.line_height == null) 0 else (h - m.text.lineHeight(m.style)) / 2;
    var brackets: decorations.Brackets = .{};
    var bracket_at: usize = 0;
    for (first..last) |row| {
        const r = lines.range(row);
        const top = @as(f32, @floatFromInt(row)) * h - y;
        const line = str[r.start..r.end];
        if (p.ornaments.brackets) brackets.scan(str[bracket_at..r.start]);
        decorations.paintText(cv, m, line, r, -x, top + text_top, p.ornaments.styled_runs, if (p.ornaments.brackets) &brackets else null);
        bracket_at = r.end;
        decorations.spaces(cv, m, line, .{
            .x = x,
            .y = top,
            .width = viewport.w,
            .height = h,
            .range = r,
            .logical_start = false,
        }, p.ornaments, d, p.secondary, p.focused);
        if (d.mark == null) decorations.paintAnnotations(cv, m, line, .{
            .x = x,
            .y = top,
            .width = viewport.w,
            .height = h,
            .range = r,
            .logical_start = false,
        }, p.ornaments);
        if (d.mark) |mark| if (mark.start < r.end and mark.end > r.start) {
            const left = m.width(str[r.start..@max(r.start, mark.start)], false);
            const right = m.width(str[r.start..@min(r.end, mark.end)], false);
            cv.rect(.{ .x = left - x, .y = top + h - stroke, .w = right - left, .h = stroke }, c.theme.accent, 0);
        };
    }
    const appearance_focus = a.cursor_blink or a.cursor_animation or a.cursor_shape != .bar or a.reduce_motion;
    const active = p.focused and (c.window_active or !appearance_focus);
    const motion = p.motion;
    const was_active = motion.frame != null and motion.frame.? +| 1 >= c.frame_no;
    motion.frame = if (active) c.frame_no else null;
    if (!active) return pos;
    const now = c.time_ms;
    const motion_allowed = !a.reduce_motion and !c.theme.reduce_motion and d.mark == null;
    const smooth = a.cursor_animation and motion_allowed and was_active and !c.input.pointer_down and !c.input.released;
    if (!smooth) {
        motion.from = primary.point;
    } else if (!std.meta.eql(primary.point, motion.target)) {
        motion.from = motion.position(now);
        motion.moved_at = now;
    }
    motion.target = primary.point;
    const moving = smooth and !std.meta.eql(motion.from, motion.target) and now -| motion.moved_at < 100;
    const blink = a.cursor_blink and motion_allowed;
    if (!was_active or !motion.blinking or p.reset_blink or moving) motion.blink_epoch = now;
    motion.blinking = blink;
    const elapsed = now -| motion.blink_epoch;
    if (blink) nextFrame(c, @intCast(500 - elapsed % 500));
    if (moving) nextFrame(c, @intCast(@min(16, 100 - (now -| motion.moved_at))));
    if (!blink or elapsed / 500 % 2 == 0) {
        const at = if (moving) motion.position(now) else primary.point;
        paintCaret(cv, primary, .{ .x = at.x - x, .y = at.y - y }, viewport, shape, h, stroke, c.theme.accent);
        for (p.secondary) |cur| {
            const row = lines.index(cur.caret.at, cur.caret.upstream);
            if (row < first or row >= last) continue;
            const box = cursorBox(m, lines, cur.caret, shape);
            paintCaret(cv, box, .{ .x = box.point.x - x, .y = box.point.y - y }, viewport, shape, h, stroke, c.theme.accent);
        }
    }
    return pos; // IME and hit testing always use the logical destination, not the animation.
}

fn nextFrame(c: *context.Context, delay: u32) void {
    c.frame_after_ms = @min(c.frame_after_ms orelse delay, delay);
}

fn paintCaret(cv: *Canvas, box: CursorBox, at: types.Point, viewport: types.Size, shape: Appearance.CursorShape, h: f32, stroke: f32, ink: Color) void {
    if (shape == .bar) {
        cv.rect(.{ .x = at.x, .y = at.y, .w = stroke, .h = h }, ink, 0);
        return;
    }
    const w = @min(@max(2 * stroke, box.advance), viewport.w);
    const edge = @min(stroke, @min(w, h) / 2);
    const bottom = at.y + h - edge;
    switch (shape) {
        .bar => unreachable,
        .block => cv.rect(.{ .x = at.x, .y = at.y, .w = w, .h = h }, if (box.has_text) ink.withAlpha(0.55) else ink, 0),
        .underline => cv.rect(.{ .x = at.x, .y = bottom, .w = w, .h = edge }, ink, 0),
        .hollow => {
            cv.rect(.{ .x = at.x, .y = at.y, .w = w, .h = edge }, ink, 0);
            cv.rect(.{ .x = at.x, .y = bottom, .w = w, .h = edge }, ink, 0);
            cv.rect(.{ .x = at.x, .y = at.y + edge, .w = edge, .h = h - 2 * edge }, ink, 0);
            cv.rect(.{ .x = at.x + w - edge, .y = at.y + edge, .w = edge, .h = h - 2 * edge }, ink, 0);
        },
    }
}

fn highlight(cv: *Canvas, m: Metrics, lines: Lines, r: Range, first: usize, last: usize, scroll: types.Point, color: Color, radius: f32) void {
    if (r.start == r.end) return;
    const h = m.lineHeight();
    const from = @max(first, lines.index(r.start, false));
    const end = @min(last, lines.index(r.end, false) + 1);
    if (from >= end) return;
    for (from..end) |row| {
        const line = lines.range(row);
        if (r.start > line.end or r.end <= line.start) continue;
        const left = m.width(lines.text[line.start..@max(r.start, line.start)], false);
        const right = m.width(lines.text[line.start..@min(r.end, line.end)], false);
        const tail: f32 = if (r.end > line.end and line.end < lines.text.len and (lines.text[line.end] == '\n' or lines.text[line.end] == '\r')) h / 3 else 0;
        cv.rect(.{ .x = left - scroll.x, .y = @as(f32, @floatFromInt(row)) * h - scroll.y, .w = right - left + tail, .h = h }, color, radius);
    }
}

fn overlaps(a: Range, b: Range) bool {
    return a.start < b.end and b.start < a.end and a.start != a.end and b.start != b.end;
}

fn occurrences(cv: *Canvas, m: Metrics, lines: Lines, selected: Range, secondary: []const Secondary, first: usize, last: usize, scroll: types.Point, color: Color, radius: f32) void {
    const str = lines.text;
    const needle = str[selected.start..selected.end];
    if (needle.len == 0 or std.mem.trim(u8, needle, " \t\r\n").len == 0 or std.mem.indexOfAny(u8, needle, "\r\n") != null) return;
    var at = lines.rows[first].start -| (needle.len - 1);
    const limit = if (last < lines.rows.len) lines.rows[last].start else str.len;
    search: while (at < limit) {
        const start = std.mem.findPos(u8, str[0..@min(str.len, limit +| (needle.len - 1))], at, needle) orelse break;
        const end = start + needle.len;
        if (m.clusters and (grapheme.floor(str, start) != start or grapheme.floor(str, end) != end)) {
            at = next(str, start);
            continue;
        }
        at = end;
        const r: Range = .{ .start = start, .end = end };
        if (overlaps(r, selected)) continue;
        for (secondary) |cur| if (overlaps(r, cur.selection)) continue :search;
        highlight(cv, m, lines, r, first, last, scroll, color, radius);
    }
}

fn over(fg: Color, bg: Color) Color {
    return mix(bg, fg, fg.a);
}

fn mix(a: Color, b: Color, t: f32) Color {
    return .{ .r = a.r + (b.r - a.r) * t, .g = a.g + (b.g - a.g) * t, .b = a.b + (b.b - a.b) * t };
}

// Adjust the fill rather than splitting text runs, which would change shaping and hit positions.
fn contrastFill(ink: Color, fill: Color, minimum: f32) Color {
    if (!(minimum > 0)) return fill;
    const target = @min(minimum, 106);
    const fg = contrast.luminance(ink);
    if (contrast.fromLuminances(fg, contrast.luminance(fill)) >= target) return fill;
    const best: Color = if (contrast.fromLuminances(fg, 1) >= contrast.fromLuminances(fg, 0)) .white else .black;
    if (contrast.fromLuminances(fg, contrast.luminance(best)) < target) return best;
    var lo: f32 = 0;
    var hi: f32 = 1;
    for (0..10) |_| {
        const mid = (lo + hi) / 2;
        if (contrast.fromLuminances(fg, contrast.luminance(mix(fill, best, mid))) < target) lo = mid else hi = mid;
    }
    return mix(fill, best, hi);
}

fn reveal(offset: f32, at: f32, room: f32) f32 {
    return std.math.clamp(offset, @max(0, at - room), at);
}

fn count(s: []const u8) usize {
    var n: usize = 0;
    for (s) |b| n += @intFromBool(b & 0xc0 != 0x80);
    return n;
}
