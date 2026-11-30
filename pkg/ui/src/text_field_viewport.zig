//! Line number gutter and manually scrollable viewport for document fields.
const std = @import("std");
const visual = @import("text_field_visual.zig");
const types = @import("types.zig");
const Context = @import("context.zig").Context;
const widgets = @import("widgets.zig");
const canvas = @import("canvas.zig").canvas;

pub const Options = struct {
    pub const Marker = @import("text_field_viewport.zig").Marker;
    line_numbers: ?enum { absolute, relative, wrapped } = null,
    min_digits: u8 = 3,
    scroll: ?Scroll = null,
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

pub const Marker = struct { line: usize, color: types.Color };

pub fn gutterWidth(m: visual.Metrics, text: []const u8, opts: Options, width: f32) f32 {
    if (opts.line_numbers == null) return 0;
    var count = 1 + std.mem.count(u8, text, "\n");
    var digits: usize = 1;
    while (count >= 10) : (count /= 10) digits += 1;
    return @min(width / 2, m.width("0", false) * f(@max(digits, opts.min_digits) + 2));
}

pub fn drawGutter(c: *Context, m: visual.Metrics, lines: visual.Lines, d: visual.Display, opts: Options, width: f32, height: f32, scroll: f32, focused: bool) void {
    if (width <= 0) return;
    const mode = opts.line_numbers orelse return;
    const cv = canvas(c, .{ .width = .{ .px = width }, .height = .{ .px = height } });
    const h = m.lineHeight();
    const first = @min(lines.rows.len, @as(usize, @intFromFloat(@floor(scroll / h))));
    const last = @min(lines.rows.len, @as(usize, @intFromFloat(@ceil((scroll + height) / h))));
    const active = lines.index(d.caret.at, d.caret.upstream);
    const active_line = 1 + std.mem.count(u8, lines.text[0..lines.rows[active].start], "\n");
    var number = if (first < last) 1 + std.mem.count(u8, lines.text[0..lines.rows[first].start], "\n") else 1;
    for (first..last) |row| {
        const at = lines.rows[row].start;
        const new_line = at == 0 or lines.text[at - 1] == '\n';
        if (row != first and new_line) number += 1;
        if (!new_line and mode != .wrapped) continue;
        const current = if (mode == .wrapped) row == active else number == active_line;
        const shown = if (!focused or mode == .absolute or current) number else switch (mode) {
            .absolute => unreachable,
            .relative => @max(number, active_line) - @min(number, active_line),
            .wrapped => @max(row, active) - @min(row, active),
        };
        const label = c.alloc().print("{d}", .{shown}) catch @panic("out of memory");
        cv.text(.{ .x = @max(0, width - m.width(label, false) - c.theme.controls.inset), .y = f(row) * h - scroll + (h - m.text.lineHeight(m.style)) / 2 }, label, m.style, if (current and focused) c.theme.text else c.theme.muted);
    }
}

pub const Bars = struct {
    grab: types.Point = .{ .x = -1, .y = -1 },
    max: types.Point = .{},
    width: f32 = 0,
    width_revision: ?u64 = null,
    width_style: @import("text.zig").TextStyle = .{},
    font_delta: f32 = 0,

    pub fn zoom(self: *Bars, c: *const Context, hovered_now: bool, prefs: ?Scroll, size: *f32) bool {
        if (!(prefs orelse return false).wheel_zoom) return false;
        const step = if (hovered_now and c.input.pointer_mods.ctrl and !c.input.pointer_mods.alt_gr)
            c.input.wheel.y / @import("input.zig").wheel_points_per_notch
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
        const longest_width = if (event.wrapped) 0 else self.longest(m, lines, event.revision);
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
            scroll.y = reveal(scroll.y, f(row) * h, size.h, h, prefs.vertical_margin * h);
        }
        scroll.x = std.math.clamp(scroll.x, 0, self.max.x);
        scroll.y = std.math.clamp(scroll.y, 0, self.max.y);
    }

    fn longest(self: *Bars, m: visual.Metrics, lines: visual.Lines, revision: ?u64) f32 {
        // Font names and feature slices may be borrowed from a retired config, so do not retain them.
        const style = m.style;
        if (revision != null and self.width_revision == revision and style.font.family == null and style.font.fallbacks.len == 0 and style.font.features.len == 0 and
            self.width_style.size == style.size and self.width_style.weight == style.weight and self.width_style.mono == style.mono and self.width_style.tab_stop == style.tab_stop) return self.width;
        var width: f32 = 0;
        for (0..lines.rows.len) |row| {
            const r = lines.range(row);
            width = @max(width, m.width(lines.text[r.start..r.end], false));
        }
        self.width = width;
        self.width_revision = if (style.font.family == null and style.font.fallbacks.len == 0 and style.font.features.len == 0) revision else null;
        self.width_style = .{ .size = style.size, .weight = style.weight, .mono = style.mono, .tab_stop = style.tab_stop };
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

pub const Events = struct { hovered: bool, reveal: bool, wrapped: bool, revision: ?u64 };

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

fn mark(cv: *@import("canvas.zig").Canvas, lines: visual.Lines, height: f32, offset: usize, color: types.Color) void {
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
