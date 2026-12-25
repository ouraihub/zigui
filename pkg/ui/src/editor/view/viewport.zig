//! Line number gutter and manually scrollable viewport for document fields.
const std = @import("std");
const visual = @import("visual.zig");
const types = @import("../../core/types.zig");
const Context = @import("../../frame/context.zig").Context;
const widgets = @import("../../widgets/primitives.zig");
const canvas = @import("../../frame/canvas.zig").canvas;

pub const Minimap = struct {
    pub const Show = enum { auto, always, never };
    pub const DisplayIn = enum { all_editors, active_editor };
    pub const Thumb = enum { hover, always };
    pub const ThumbBorder = enum { full, left_open, right_open, left_only, none };
    pub const LineHighlight = enum { none, gutter, line, all };
    show: Show = .never,
    display_in: DisplayIn = .all_editors,
    thumb: Thumb = .always,
    thumb_border: ThumbBorder = .left_open,
    current_line_highlight: LineHighlight = .line,
    max_width_columns: u16 = 80,
};

pub const Sticky = struct {
    enabled: bool = false,
    max_lines: u8 = 5,
};

pub const Options = struct {
    pub const Marker = @import("viewport.zig").Marker;
    line_numbers: ?enum { absolute, relative, wrapped } = null,
    min_digits: u8 = 3,
    gutter_marks: []const Options.Marker = &.{},
    gutter_mark_width: f32 = 3,
    scroll: ?Scroll = null,
    minimap: ?Minimap = null,
    sticky: Sticky = .{},
};

pub const Scroll = struct {
    beyond: enum { off, one_page, margin } = .off,
    vertical_margin: f32 = 0,
    horizontal_margin: f32 = 0,
    sensitivity: f32 = 1,
    fast_sensitivity: f32 = 4,
    click_reveal: bool = false,
    wheel_zoom: bool = false,
    bars: enum { auto, always, never } = .never,
    horizontal: bool = true,
    vertical: bool = true,
    cursors: bool = false,
    selected_text: bool = false,
    /// Borrowed markers at zero-based logical lines, sorted by line.
    markers: []const Marker = &.{},
    vertical_name: []const u8 = "Vertical scrollbar",
    horizontal_name: []const u8 = "Horizontal scrollbar",
};

pub const Marker = struct { line: usize, color: types.Color, hollow: bool = false };

pub fn gutterWidth(m: visual.Metrics, text: []const u8, opts: Options, width: f32) f32 {
    if (opts.line_numbers == null) return if (opts.gutter_marks.len == 0) 0 else @min(width / 2, opts.gutter_mark_width + 2);
    var count = 1 + std.mem.count(u8, text, "\n");
    var digits: usize = 1;
    while (count >= 10) : (count /= 10) digits += 1;
    return @min(width / 2, m.width("0", false) * f(@max(digits, opts.min_digits) + 2));
}

pub fn drawGutter(c: *Context, m: visual.Metrics, lines: visual.Lines, d: visual.Display, opts: Options, width: f32, height: f32, scroll: f32, focused: bool) void {
    if (width <= 0) return;
    const mode = opts.line_numbers;
    const cv = canvas(c, .{ .width = .{ .px = width }, .height = .{ .px = height } });
    const h = m.lineHeight();
    const first = @min(lines.rows.len, @as(usize, @intFromFloat(@floor(scroll / h))));
    const last = @min(lines.rows.len, @as(usize, @intFromFloat(@ceil((scroll + height) / h))));
    const active = lines.index(d.caret.at, d.caret.upstream);
    const active_line = 1 + std.mem.count(u8, lines.text[0..lines.rows[active].start], "\n");
    var number = if (first < last) 1 + std.mem.count(u8, lines.text[0..lines.rows[first].start], "\n") else 1;
    var previous = if (first < last) lines.rows[first].start else 0;
    var marker: usize = 0;
    while (marker < opts.gutter_marks.len and opts.gutter_marks[marker].line + 1 < number) : (marker += 1) {}
    for (first..last) |row| {
        const at = lines.rows[row].start;
        if (row != first) {
            number += std.mem.count(u8, lines.text[previous..at], "\n");
            previous = at;
        }
        while (marker < opts.gutter_marks.len and opts.gutter_marks[marker].line + 1 < number) : (marker += 1) {}
        if (marker < opts.gutter_marks.len and opts.gutter_marks[marker].line + 1 == number) {
            const item = opts.gutter_marks[marker];
            const w = @min(width, opts.gutter_mark_width);
            const y = f(row) * h - scroll;
            if (item.hollow and w >= 3 and h >= 3) {
                cv.rect(.{ .x = width - w, .y = y, .w = 1, .h = h }, item.color, 0);
                cv.rect(.{ .x = width - 1, .y = y, .w = 1, .h = h }, item.color, 0);
                cv.rect(.{ .x = width - w, .y = y, .w = w, .h = 1 }, item.color, 0);
                cv.rect(.{ .x = width - w, .y = y + h - 1, .w = w, .h = 1 }, item.color, 0);
            } else cv.rect(.{ .x = width - w, .y = y, .w = w, .h = h }, item.color, 0);
        }
        const numbering = mode orelse continue;
        const new_line = row == first or at == 0 or lines.text[at - 1] == '\n';
        if (!new_line and numbering != .wrapped) continue;
        const current = if (numbering == .wrapped) row == active else number == active_line;
        const shown = if (!focused or numbering == .absolute or current) number else switch (numbering) {
            .absolute => unreachable,
            .relative => @max(number, active_line) - @min(number, active_line),
            .wrapped => @max(row, active) - @min(row, active),
        };
        const label = c.alloc().print("{d}", .{shown}) catch @panic("out of memory");
        cv.text(.{ .x = @max(0, width - m.width(label, false) - c.theme.controls.inset), .y = f(row) * h - scroll + (h - m.text.lineHeight(m.style)) / 2 }, label, m.style, if (current and focused) c.theme.text else c.theme.muted);
    }
}

pub fn visibleMinimap(prefs: ?Minimap, focused: bool, text: []const u8, rows: usize) ?Minimap {
    const p = prefs orelse return null;
    if (p.show == .never or (p.display_in == .active_editor and !focused)) return null;
    if (p.show == .auto and std.mem.count(u8, text, "\n") < rows) return null;
    return p;
}

pub fn minimapWidth(m: visual.Metrics, prefs: ?Minimap) f32 {
    const p = prefs orelse return 0;
    if (p.show == .never) return 0;
    return @max(32, @min(240, m.width("0", false) * f(@as(usize, @max(@as(u16, 1), p.max_width_columns)) / 4)));
}

/// Draws a compact line map. The caller reserves minimapWidth in its row layout.
pub fn drawMinimap(c: *Context, m: visual.Metrics, lines: visual.Lines, d: visual.Display, prefs: Minimap, size: types.Size, scroll: *types.Point, max_scroll: f32) void {
    if (size.w < 8 or size.h < 8) return;
    c.key("editor-minimap");
    const rail = widgets.div(c).size(size.w, size.h).clip();
    defer rail.end();
    const hit = rail.interact(.{ .name = "Minimap", .focusable = false, .preserve_focus = true, .cursor = .hand });
    const total = f(lines.rows.len) * m.lineHeight();
    const thumb_h = std.math.clamp(size.h * size.h / @max(size.h, total), 4, size.h);
    const travel = size.h - thumb_h;
    if (travel > 0 and (c.active == hit.id or c.released_active == hit.id)) if (c.rectOf(hit.id)) |rect| {
        const next = std.math.clamp((c.input.pointer.y - rect.y - thumb_h / 2) / travel, 0, 1) * max_scroll;
        if (next != scroll.y) {
            scroll.y = next;
            c.changed = true;
        }
    };
    const cv = canvas(c, .{ .width = .{ .px = size.w }, .height = .{ .px = size.h } });
    const count = @min(lines.rows.len, @as(usize, @intFromFloat(@min(@ceil(size.h), 1024))));
    const row_h = size.h / f(count);
    const columns = @max(1, @as(usize, prefs.max_width_columns));
    for (0..count) |i| {
        const r = lines.range(i * lines.rows.len / count);
        const body = std.mem.trimEnd(u8, lines.text[r.start..r.end], " \t");
        const indent = @min(columns, leadingIndent(body));
        const end = @min(columns, body.len);
        if (end > indent) cv.rect(.{ .x = size.w * f(indent) / f(columns), .y = f(i) * row_h, .w = @max(1, size.w * f(end - indent) / f(columns)), .h = @max(1, row_h * 0.55) }, c.theme.muted.withAlpha(0.55), 0);
    }
    const active_y = size.h * f(lines.index(d.caret.at, d.caret.upstream)) / f(lines.rows.len);
    const highlight = prefs.current_line_highlight;
    if (highlight == .line or highlight == .all) cv.rect(.{ .y = active_y, .w = size.w, .h = @max(1, row_h) }, c.theme.focus.withAlpha(0.22), 0);
    if (highlight == .gutter or highlight == .all) cv.rect(.{ .y = active_y, .w = 3, .h = @max(1, row_h) }, c.theme.accent, 0);
    if (prefs.thumb == .hover and !hit.hovered and c.active != hit.id) return;
    const top = if (max_scroll > 0) travel * std.math.clamp(scroll.y / max_scroll, 0, 1) else 0;
    cv.rect(.{ .y = top, .w = size.w, .h = thumb_h }, c.theme.muted.withAlpha(0.24), 0);
    const border = prefs.thumb_border;
    if (border == .full or border == .right_open or border == .left_only) cv.rect(.{ .y = top, .w = 1, .h = thumb_h }, c.theme.border, 0);
    if (border == .full or border == .left_open) cv.rect(.{ .x = size.w - 1, .y = top, .w = 1, .h = thumb_h }, c.theme.border, 0);
    if (border != .none and border != .left_only) {
        cv.rect(.{ .y = top, .w = size.w, .h = 1 }, c.theme.border, 0);
        cv.rect(.{ .y = top + thumb_h - 1, .w = size.w, .h = 1 }, c.theme.border, 0);
    }
}

/// Sticky rows use bounded indentation and Markdown heading heuristics; no parser is required.
pub fn drawStickyScroll(c: *Context, m: visual.Metrics, lines: visual.Lines, prefs: Sticky, size: types.Size, scroll: types.Point, focused: bool) void {
    if (!prefs.enabled or size.w <= 0 or size.h <= 0) return;
    const h = m.lineHeight();
    const first = @min(lines.rows.len - 1, @as(usize, @intFromFloat(@floor(scroll.y / h))));
    if (first == 0) return;
    var rows: [8]usize = undefined;
    var count: usize = 0;
    const limit = @min(rows.len, prefs.max_lines, @as(usize, @intFromFloat(@floor(size.h / h / 3))));
    var row = first;
    const current = lines.range(first);
    var indent = leadingIndent(lines.text[current.start..current.end]);
    const start = first -| 512;
    while (row > start and count < limit) {
        row -= 1;
        const r = lines.range(row);
        if (r.start != 0 and lines.text[r.start - 1] != '\n') continue;
        const text = lines.text[r.start..r.end];
        if (std.mem.trim(u8, text, " \t\r").len == 0) continue;
        const level = leadingIndent(text);
        if (isHeading(text) or level < indent) {
            rows[count] = row;
            count += 1;
            indent = level;
        }
    }
    if (count == 0) return;
    const box = widgets.div(c).absolute(0, 0).size(size.w, h * f(count)).clip();
    defer box.end();
    const cv = canvas(c, .{ .width = .{ .px = size.w }, .height = .{ .px = h * f(count) } });
    cv.rect(.{ .w = size.w, .h = h * f(count) }, c.theme.surface, 0);
    for (0..count) |i| {
        const r = lines.range(rows[count - i - 1]);
        cv.text(.{ .x = 4 - scroll.x, .y = h * f(i) }, lines.text[r.start..r.end], m.style, if (focused) c.theme.text else c.theme.muted);
    }
}

fn leadingIndent(text: []const u8) usize {
    var n: usize = 0;
    for (text) |ch| switch (ch) {
        ' ' => n += 1,
        '\t' => n += 4,
        else => return n,
    };
    return n;
}

fn isHeading(text: []const u8) bool {
    const trimmed = std.mem.trimStart(u8, text, " \t");
    return trimmed.len >= 2 and trimmed[0] == '#';
}

pub const Bars = struct {
    grab: types.Point = .{ .x = -1, .y = -1 },
    max: types.Point = .{},
    width: f32 = 0,
    width_revision: ?u64 = null,
    width_style: @import("../../text/system.zig").TextStyle = .{},
    font_delta: f32 = 0,

    pub fn zoom(self: *Bars, c: *const Context, hovered_now: bool, prefs: ?Scroll, size: *f32) bool {
        if (!(prefs orelse return false).wheel_zoom) return false;
        const step = if (hovered_now and c.input.pointer_mods.ctrl and !c.input.pointer_mods.alt_gr)
            c.input.wheel.y / @import("../../core/input.zig").wheel_points_per_notch
        else
            0;
        if (step == 0 and self.font_delta == 0) return false;
        const requested = std.math.clamp(size.* + self.font_delta + step, 8, 64);
        self.font_delta = requested - size.*;
        size.* = requested;
        return step != 0;
    }
    pub fn layout(self: *Bars, c: *Context, m: visual.Metrics, lines: visual.Lines, d: visual.Display, size: types.Size, prefs: Scroll, scroll: *types.Point, event: Events) void {
        const h = m.lineHeight();
        const col = m.width(" ", false);
        const rows = f(lines.rows.len) * h;
        const extra = switch (prefs.beyond) {
            .off => 0,
            .one_page => @max(0, size.h - h),
            .margin => prefs.vertical_margin * h,
        };
        const longest_width = if (event.wrapped) 0 else self.longest(m, lines, if (lines.explicit_ends) null else event.revision);
        self.max = .{ .x = if (event.wrapped) 0 else @max(0, longest_width + c.theme.controls.stroke - size.w), .y = @max(0, rows + extra - size.h) };
        const wheel = c.input.wheel;
        const scale = if (c.input.pointer_mods.alt) prefs.fast_sensitivity else prefs.sensitivity;
        if (event.hovered and !(prefs.wheel_zoom and c.input.pointer_mods.ctrl and !c.input.pointer_mods.alt_gr)) {
            scroll.x += wheel.x * scale;
            scroll.y += wheel.y * scale;
        }
        if (event.reveal) {
            const row = lines.index(d.caret.at, d.caret.upstream);
            const line = lines.range(row);
            const x = m.width(lines.text[line.start..std.math.clamp(d.caret.at, line.start, line.end)], false);
            scroll.x = reveal(scroll.x, x, size.w, @max(1, c.theme.controls.stroke), prefs.horizontal_margin * col);
            const top = f(row) * h;
            scroll.y = switch (event.jump_alignment orelse .minimum) {
                .minimum => reveal(scroll.y, top, size.h, h, prefs.vertical_margin * h),
                .top => top,
                .center => top - (size.h - h) / 2,
                .preserve => blk: {
                    const origin = event.origin orelse break :blk top - (size.h - h) / 2;
                    const origin_y = f(lines.index(origin.at, origin.upstream)) * h - scroll.y;
                    break :blk if (origin_y >= 0 and origin_y + h <= size.h) top - origin_y else top - (size.h - h) / 2;
                },
            };
        }
        scroll.x = std.math.clamp(scroll.x, 0, self.max.x);
        scroll.y = std.math.clamp(scroll.y, 0, self.max.y);
    }

    fn longest(self: *Bars, m: visual.Metrics, lines: visual.Lines, revision: ?u64) f32 {
        // Font names and feature slices may be borrowed from a retired config, so do not retain them.
        const style = m.style;
        const cacheable = style.font.family == null and style.font.fallbacks.len == 0 and
            style.font.features.len == 0;
        if (cacheable and revision != null and self.width_revision == revision and
            self.width_style.size == style.size and self.width_style.weight == style.weight and
            self.width_style.italic == style.italic and self.width_style.mono == style.mono and
            self.width_style.tab_stop == style.tab_stop) return self.width;
        var width: f32 = 0;
        for (0..lines.rows.len) |row| {
            const r = lines.range(row);
            width = @max(width, m.width(lines.text[r.start..r.end], false));
        }
        self.width = width;
        self.width_revision = if (cacheable) revision else null;
        self.width_style = .{
            .size = style.size,
            .weight = style.weight,
            .italic = style.italic,
            .mono = style.mono,
            .tab_stop = style.tab_stop,
        };
        return width;
    }

    pub fn draw(self: *Bars, c: *Context, size: types.Size, prefs: Scroll, scroll: *types.Point, hovered: bool, lines: visual.Lines, d: visual.Display, secondary: []const visual.Secondary) void {
        if (!c.input.pointer_down and !c.input.released) self.grab = .{ .x = -1, .y = -1 };
        if (prefs.bars == .never or size.w < 16 or size.h < 16) return;
        const show = prefs.bars == .always or hovered or self.grab.x >= 0 or self.grab.y >= 0;
        if (!show) return;
        const hbar = prefs.horizontal and self.max.x > 0;
        const vbar = prefs.vertical and self.max.y > 0;
        if (hbar) bar(c, false, size, vbar, self.max.x, &scroll.x, &self.grab.x, prefs, lines, d, secondary);
        if (vbar) bar(c, true, size, hbar, self.max.y, &scroll.y, &self.grab.y, prefs, lines, d, secondary);
    }
};

test "sticky scope heuristics recognize indentation and headings" {
    try std.testing.expectEqual(@as(usize, 6), leadingIndent("      child"));
    try std.testing.expectEqual(@as(usize, 4), leadingIndent("\tchild"));
    try std.testing.expect(isHeading("  ## section"));
    try std.testing.expect(!isHeading("  #"));
}

pub const Events = struct {
    hovered: bool,
    reveal: bool,
    wrapped: bool,
    revision: ?u64,
    jump_alignment: ?@import("../../widgets/containers.zig").ListReveal.Alignment = null,
    origin: ?visual.Caret = null,
};

fn bar(c: *Context, vertical: bool, size: types.Size, other: bool, max: f32, offset: *f32, grab: *f32, prefs: Scroll, lines: visual.Lines, d: visual.Display, secondary: []const visual.Secondary) void {
    const w: f32 = 8;
    const span = if (vertical) size.h else size.w;
    const track_len = span - if (other) w else @as(f32, 0);
    const thumb = std.math.clamp(track_len * span / (span + max), @min(track_len, 16), track_len);
    const travel = track_len - thumb;
    const start = travel * offset.* / max;
    c.key(if (vertical) "editor-v-scroll" else "editor-h-scroll");
    const track = if (vertical) widgets.div(c).absolute(size.w - w, 0).size(w, track_len) else widgets.div(c).absolute(0, size.h - w).size(track_len, w);
    defer track.end();
    const hit = track.interact(.{ .name = if (vertical) prefs.vertical_name else prefs.horizontal_name, .focusable = false, .preserve_focus = true, .cursor = if (vertical) .resize_ns else .resize_ew });
    if (travel > 0 and (c.active == hit.id or c.released_active == hit.id)) if (c.rectOf(hit.id)) |rect| {
        const local = if (vertical) c.input.pointer.y - rect.y else c.input.pointer.x - rect.x;
        if (c.input.pressed) grab.* = if (local >= start and local <= start + thumb) local - start else thumb / 2;
        if (grab.* >= 0) {
            offset.* = std.math.clamp((local - grab.*) / travel, 0, 1) * max;
            c.changed = true;
        }
    };
    if (c.input.released) grab.* = -1;
    const cv = canvas(c, .{ .width = .{ .px = if (vertical) w else track_len }, .height = .{ .px = if (vertical) track_len else w } });
    cv.rect(.{ .w = if (vertical) w else track_len, .h = if (vertical) track_len else w }, c.theme.surface.withAlpha(0.85), 0);
    cv.rect(if (vertical) .{ .y = start, .w = w, .h = thumb } else .{ .x = start, .w = thumb, .h = w }, c.theme.muted.withAlpha(0.65), w / 2);
    if (!vertical) return;
    if (d.mark == null) {
        var line: usize = 0;
        var byte: usize = 0;
        for (prefs.markers) |item| {
            while (line < item.line) : (line += 1) {
                byte = 1 + (std.mem.indexOfScalarPos(u8, lines.text, byte, '\n') orelse break);
            }
            if (line != item.line) break;
            mark(cv, lines, track_len, byte, item.color);
        }
    }
    if (prefs.selected_text and d.mark == null and d.selection.end > d.selection.start) {
        const selected = lines.text[d.selection.start..d.selection.end];
        var at: usize = 0;
        var count: usize = 0;
        while (count < 256) : (count += 1) {
            const found = std.mem.indexOfPos(u8, lines.text, at, selected) orelse break;
            mark(cv, lines, track_len, found, c.theme.focus);
            at = found + selected.len;
        }
    }
    if (prefs.cursors) {
        mark(cv, lines, track_len, d.caret.at, c.theme.accent);
        for (secondary) |cursor| mark(cv, lines, track_len, cursor.caret.at, c.theme.accent);
    }
}

fn mark(
    cv: *@import("../../frame/canvas.zig").Canvas,
    lines: visual.Lines,
    height: f32,
    offset: usize,
    color: types.Color,
) void {
    const y = height * f(lines.index(offset, false)) / f(lines.rows.len);
    cv.rect(.{ .x = 1, .y = @min(height - 2, y), .w = 6, .h = 2 }, color, 0);
}

fn f(n: usize) f32 {
    return @floatFromInt(n);
}

fn reveal(offset: f32, at: f32, span: f32, cell: f32, wanted: f32) f32 {
    const room = @max(0, span - cell);
    const margin = @min(wanted, room / 2);
    return std.math.clamp(offset, at - room + margin, at - margin);
}
