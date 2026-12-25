//! Controlled value widgets. All geometry and colors come from the current theme.
const std = @import("std");
const Context = @import("../frame/context.zig").Context;
const Mods = @import("../core/input.zig").Mods;
const widgets = @import("primitives.zig");
const media = @import("media.zig");
const div = widgets.div;
const text = widgets.text;

/// Toggles `value` on click or Space/Enter when focused. The label must outlive the frame.
pub fn toggle(c: *Context, label: []const u8, value: *bool) widgets.Response {
    return toggleStyled(c, label, value, .{});
}

pub const ToggleOptions = struct {
    key: ?[]const u8 = null,
    show_label: bool = true,
    track_width: ?f32 = null,
    inactive_thumb: ?@import("../core/types.zig").Color = null,
};

/// A switch whose accessible name can be kept out of the visible label.
pub fn toggleStyled(c: *Context, label: []const u8, value: *bool, opts: ToggleOptions) widgets.Response {
    c.key(opts.key orelse label);
    const th = c.theme;
    const m = th.controls;
    const row = div(c).row().itemsCenter().gap(m.gap);
    defer row.end();
    const it = row.interact(.{ .name = label });
    if (it.clicked) value.* = !value.*;
    c.node(row.index).semantic = .{ .toggle = value.* };
    const h = m.toggle_height;
    const width = @max(h, opts.track_width orelse 2 * h);
    const dot = @max(0, h - 2 * m.inset);
    const edge = if (it.focused) th.focus else th.border;
    const fill = if (value.*) th.accent else if (it.hovered) th.surface_hover else th.surface;
    {
        const track = div(c).size(width, h).rounded(h / 2)
            .border(edge, if (it.focused) m.focus_width else m.stroke).bg(fill);
        defer track.end();
        const x = if (value.*) width - dot - m.inset else m.inset;
        const ink = if (value.*) th.accent_text else opts.inactive_thumb orelse th.accent_text;
        div(c).absolute(x, m.inset).size(dot, dot).rounded(dot / 2).bg(ink).end();
    }
    if (opts.show_label) text(c, label, .{});
    return .{
        .clicked = it.clicked,
        .hovered = it.hovered,
        .pressed = it.pressed,
        .focused = it.focused,
    };
}

/// A horizontal unit interval. Drag or click to set it, arrows change it by 0.05,
/// and Home/End select the bounds. Nonfinite input displays as zero.
pub fn slider(c: *Context, label: []const u8, value: *f32) void {
    sliderStyled(c, label, label, value, null);
}

pub const DiscreteSliderOptions = struct {
    width: f32,
    stops: []const []const u8,
    icon: ?media.Icon = null,
    /// Height of each directly selectable caption below the rail.
    caption_height: f32,
};

/// Renders a labeled, snapping rail with an optional icon in its value pill.
/// `key` stays stable as `label` changes. Returns true for a value change or an
/// explicit caption activation, even when that caption was already selected.
pub fn discreteSlider(c: *Context, key: []const u8, label: []const u8, value: *usize, opts: DiscreteSliderOptions) bool {
    if (opts.stops.len < 2) {
        value.* = 0;
        return false;
    }
    const last = opts.stops.len - 1;
    const before = value.*;
    const intervals: f32 = @floatFromInt(last);
    var fraction = @as(f32, @floatFromInt(@min(value.*, last))) / intervals;
    c.key(key);
    const group = div(c).wFull().gap(c.theme.controls.inset);
    defer group.end();
    sliderStyled(c, "rail", label, &fraction, opts);
    value.* = @min(last, @as(usize, @intFromFloat(@round(fraction * intervals))));
    const captions = div(c).row().wFull().h(opts.caption_height);
    var activated = false;
    defer captions.end();
    for (opts.stops, 0..) |stop, i| {
        c.keyInt(i);
        const box = div(c).wFull().hFull().center().rounded(c.theme.radius).clip();
        defer box.end();
        const hit = box.interact(.{ .name = stop });
        const selected = value.* == i;
        c.node(box.index).semantic = .{ .button = .{ .selected = selected } };
        if (selected or hit.hovered) _ = box.bg(c.theme.surface_hover);
        if (hit.focused) _ = box.border(c.theme.focus, c.theme.controls.stroke);
        text(c, stop, .{ .size = c.theme.font_size * 0.8, .truncate = true });
        if (hit.clicked) {
            value.* = i;
            activated = true;
        }
    }
    return activated or before != value.*;
}

fn sliderStyled(c: *Context, key: []const u8, label: []const u8, value: *f32, discrete: ?DiscreteSliderOptions) void {
    c.key(key);
    const th = c.theme;
    const m = th.controls;
    const intervals: ?f32 = if (discrete) |opts| @floatFromInt(opts.stops.len - 1) else null;
    const w = if (discrete) |opts| opts.width else m.track_width;
    const h = if (discrete != null) @max(24, m.toggle_height) else m.toggle_height;
    const row = div(c).column().itemsStart().gap(m.inset);
    defer row.end();
    if (discrete == null) text(c, label, .{});
    const track = div(c).size(w, h);
    defer track.end();
    const it = track.interact(.{ .name = label });
    const thumb = if (discrete) |opts| blk: {
        var label_width: f32 = 0;
        const style = th.textStyle(.{ .size = th.font_size * 0.8 });
        for (opts.stops) |stop| label_width = @max(label_width, c.text.width(stop, style));
        const icon_width = if (opts.icon != null) m.icon_size + m.inset else 0;
        break :blk @min(w / 3, @ceil((label_width + icon_width) / 2) + m.inset + 1);
    } else h / 2;
    var fraction = unit(value.*);
    if (c.active == it.id or c.released_active == it.id) {
        if (c.rectOf(it.id)) |r| {
            if (r.w > 2 * thumb) {
                fraction = unit((c.input.pointer.x - r.x - thumb) / (r.w - 2 * thumb));
                if (intervals) |n| fraction = @round(fraction * n) / n;
            }
        }
    }
    if (it.focused and c.input.preedit == null and c.input.ime_commit == null) for (c.input.keys()) |e| {
        if (e.mods != (Mods{})) continue;
        const step = if (intervals) |n| 1 / n else 0.05;
        fraction = switch (e.key) {
            .left, .down => unit(fraction - step),
            .right, .up => unit(fraction + step),
            .home => 0,
            .end => 1,
            else => continue,
        };
        if (intervals) |n| fraction = @round(fraction * n) / n;
    };
    if (fraction != unit(value.*)) {
        value.* = fraction;
        c.changed = true;
    }
    c.node(track.index).semantic = .{ .slider = fraction };
    const track_h = if (discrete != null) @max(8, m.track_height) else m.track_height;
    const y = (h - track_h) / 2;
    const x = thumb + @max(0, w - 2 * thumb) * fraction;
    const start = if (discrete != null) thumb else 0;
    const width = w - 2 * start;
    div(c).absolute(start, y).size(width, track_h).rounded(track_h / 2)
        .bg(th.surface_pressed).end();
    if (x > start) div(c).absolute(start, y).size(x - start, track_h).rounded(track_h / 2)
        .bg(th.accent).end();
    if (intervals) |n| {
        const count: usize = @intFromFloat(@min(n, 32));
        const dot = @min(m.inset, track_h / 2);
        for (0..count + 1) |i| {
            const at = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(count));
            const px = thumb + @max(0, w - 2 * thumb) * at;
            const ink = if (at <= fraction) th.accent_text else th.muted;
            div(c).absolute(px - dot / 2, (h - dot) / 2)
                .size(dot, dot).rounded(dot / 2).bg(ink.withAlpha(ink.a * 0.65)).end();
        }
    }
    if (discrete) |opts| {
        const pill = div(c).absolute(x - thumb, 1).size(2 * thumb, h - 2).row().center()
            .gap(m.inset).px(m.inset).rounded(h / 2).clip().bg(th.background)
            .border(if (it.focused) th.focus else th.border, m.stroke);
        defer pill.end();
        if (opts.icon) |icon| if (w / 3 >= 22) media.iconColor(c, icon, null, th.accent);
        const last = opts.stops.len - 1;
        const index = @min(last, @as(usize, @intFromFloat(@round(fraction * intervals.?))));
        text(c, opts.stops[index], .{ .size = th.font_size * 0.8, .truncate = true });
        return;
    }
    const r = @max(0, thumb - m.inset);
    div(c).absolute(x - r, m.inset).size(2 * r, 2 * r).rounded(r)
        .border(if (it.focused) th.focus else th.accent, m.focus_width).bg(th.accent_text).end();
}

/// A read-only progress bar for a unit interval. The label must outlive the frame.
pub fn progress(c: *Context, label: []const u8, value: f32) void {
    const m = c.theme.controls;
    const bar = div(c).size(m.track_width, m.track_height)
        .rounded(m.track_height / 2).bg(c.theme.surface_pressed);
    defer bar.end();
    c.node(bar.index).name = label;
    const fraction = unit(value);
    c.node(bar.index).semantic = .{ .progress = fraction };
    const width = m.track_width * fraction;
    if (width > 0) div(c).size(width, m.track_height).rounded(m.track_height / 2)
        .bg(c.theme.accent).end();
}

/// Selects a stable labeled option. Each label is unique within its group and lives for the frame.
pub fn segmented(c: *Context, label: []const u8, options: []const []const u8, selected: *usize) void {
    c.key(label);
    const m = c.theme.controls;
    const row = div(c).row().gap(m.inset).p(m.inset).rounded(c.theme.radius).bg(c.theme.surface);
    defer row.end();
    c.node(row.index).name = label;
    c.node(row.index).semantic = .group;
    for (options, 0..) |option, i| {
        const variant: widgets.ButtonVariant = if (selected.* == i) .primary else .ghost;
        if (widgets.button(c, option, .{ .variant = variant, .selected = selected.* == i }).clicked) {
            selected.* = i;
        }
    }
}

/// Horizontal, noninteractive separator using one theme stroke.
pub fn divider(c: *Context) void {
    const index = c.leaf(.{
        .width = .fill,
        .height = .{ .px = c.theme.controls.stroke },
        .background = c.theme.border,
    }, .none);
    c.node(index).semantic = .separator;
}

fn unit(value: f32) f32 {
    return if (std.math.isFinite(value)) std.math.clamp(value, 0, 1) else 0;
}
