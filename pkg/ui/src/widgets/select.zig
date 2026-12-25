//! A dropdown that shows one value and lists its choices below, and a passive badge.
const std = @import("std");
const Context = @import("../frame/context.zig").Context;
const types = @import("../core/types.zig");
const widgets = @import("primitives.zig");
const media = @import("media.zig");
const popups = @import("popups.zig");
const div = widgets.div;

pub const SelectOptions = struct {
    /// Stable identity; defaults to `label`. Keep it independent of translated text.
    key: ?[]const u8 = null,
    /// Trigger width in logical pixels; also the list width unless overridden.
    width: f32 = 200,
    menu_width: ?f32 = null,
    /// Overrides the normal padded trigger height, not the list row height.
    height: ?f32 = null,
    /// Shown when `selected` is null, e.g. a value outside `choices`.
    placeholder: []const u8 = "",
    disabled: bool = false,
    icon_only: ?media.Icon = null,
    /// Smaller trigger padding for toolbar dropdowns. Menu rows keep their standard size.
    compact: bool = false,
};

pub const SelectResponse = struct {
    /// The trigger box, for focus restoration and tests.
    id: types.Id,
    /// The choice index picked in this frame.
    picked: ?usize = null,
};

const State = struct {
    open: bool = false,
    /// Focus moves to the selected row in the frame the list opens.
    fresh: bool = false,
};

/// Draws the trigger and, while open, the list. Enter or a click opens it; arrows move;
/// Enter or a click picks; Escape closes only the list. The accessible name is `label`.
/// The list shares one overlay slot per window with other popups, like `menu`.
pub fn select(
    c: *Context,
    label: []const u8,
    choices: []const []const u8,
    selected: ?usize,
    opts: SelectOptions,
) SelectResponse {
    std.debug.assert(choices.len > 0);
    const th = c.theme;
    const m = th.controls;
    c.key(opts.key orelse label);
    const box = if (opts.icon_only != null)
        div(c).size(24, 26).shrink(0).center().rounded(th.radius)
    else
        div(c).row().w(opts.width).shrink(0).itemsCenter().gap(if (opts.compact) 3 else m.gap)
            .px(if (opts.compact) 4 else m.button_pad_x).py(if (opts.compact) 2 else m.button_pad_y).rounded(th.radius).clip();
    if (opts.height) |height| _ = box.h(height);
    const it = box.interact(.{
        .name = label,
        .focusable = !opts.disabled,
        .cursor = if (opts.disabled) .arrow else .hand,
    });
    const state = c.useState(State, it.id);
    if (opts.disabled) state.open = false;
    // Escape closes an open list before an enclosing dialog treats it as a dismissal.
    if (state.open and c.input.preedit == null and c.input.ime_commit == null and
        c.input.keyPressed(.escape, .{}))
    {
        state.open = false;
        c.input.clearEvents();
        c.focus = it.id;
        c.changed = true;
    }
    c.node(box.index).semantic = .{ .button = .{ .disabled = opts.disabled } };
    if (it.pressed or it.hovered or state.open or opts.icon_only == null) {
        _ = box.bg(if (it.pressed) th.surface_pressed else if (it.hovered or state.open) th.surface_hover else th.surface);
    }
    if (it.focused and !opts.disabled) {
        _ = box.border(th.focus, m.focus_width);
    } else if (opts.icon_only == null) _ = box.border(th.border, m.stroke);
    if (opts.icon_only) |kind| {
        media.iconColor(c, kind, null, if (opts.disabled) th.muted else th.text);
    } else {
        {
            const value = div(c).grow(1).shrink(1).clip();
            defer value.end();
            const shown = if (selected) |i| choices[i] else opts.placeholder;
            widgets.text(c, shown, .{ .truncate = true, .color = if (opts.disabled) th.muted else th.text });
        }
        media.icon(c, if (opts.compact) .chevrons else .chevron_down, null);
    }
    // Scope the popup and its focus state to this trigger, even when the list is closed.
    defer box.end();
    if (it.clicked and !opts.disabled and !state.open) {
        state.open = true;
        state.fresh = true;
        c.changed = true;
    }
    return .{ .id = it.id, .picked = list(c, it.id, state, choices, selected, opts.menu_width orelse opts.width) };
}

fn list(
    c: *Context,
    anchor: types.Id,
    state: *State,
    choices: []const []const u8,
    selected: ?usize,
    width: f32,
) ?usize {
    const th = c.theme;
    const m = th.controls;
    const row_h = c.text.lineHeight(th.textStyle(.{})) + 2 * m.button_pad_y;
    const count: f32 = @floatFromInt(choices.len);
    const height = @min(row_h * count + 2 * m.inset, @max(row_h, c.size.h / 2));
    const was_open = state.open;
    const popup = popups.menu(c, "select-list", &state.open, anchor, .{ .w = width, .h = height }) orelse {
        if (was_open) c.focus = anchor;
        return null;
    };
    defer popup.end();
    _ = popup.panel.p(m.inset).gap(0).scrollY();
    const ids = c.alloc().alloc(types.Id, choices.len) catch @panic("select: out of memory");
    var focused: ?usize = null;
    for (choices, 0..) |choice, index| {
        c.keyInt(index);
        const row = div(c).row().wFull().h(row_h).shrink(0).px(m.gap).gap(m.gap)
            .itemsCenter().rounded(th.radius).clip();
        defer row.end();
        const it = row.interact(.{ .name = choice });
        ids[index] = it.id;
        if (it.focused) focused = index;
        const checked = selected == index;
        c.node(row.index).semantic = .{ .button = .{ .selected = checked } };
        if (it.pressed or it.focused or it.hovered) {
            _ = row.bg(if (it.pressed) th.surface_pressed else th.surface_hover);
        }
        if (checked) media.icon(c, .check, null) else div(c).w(m.icon_size).shrink(0).end();
        widgets.text(c, choice, .{ .truncate = true });
        if (it.clicked) {
            popup.dismiss();
            c.focus = anchor;
            return index;
        }
    }
    const keys = c.input.preedit == null;
    const last = choices.len - 1;
    const next = if (state.fresh)
        selected orelse 0
    else if (keys and c.input.keyPressed(.down, .{}))
        if (focused) |i| (if (i == last) 0 else i + 1) else 0
    else if (keys and c.input.keyPressed(.up, .{}))
        if (focused) |i| (if (i == 0) last else i - 1) else last
    else
        focused orelse selected orelse 0;
    state.fresh = false;
    c.setFocus(ids[next]);
    return null;
}

pub const BadgeTone = enum { neutral, accent, warning };

/// A small passive label, e.g. a category or status. Not focusable.
pub fn badge(c: *Context, label: []const u8, tone: BadgeTone) void {
    const th = c.theme;
    const m = th.controls;
    c.key(label);
    const ink = switch (tone) {
        .neutral => th.muted,
        .accent => th.accent,
        .warning => th.focus,
    };
    const b = div(c).row().shrink(0).px(m.inset * 2).py(1).rounded(th.radius)
        .border(ink, m.stroke).itemsCenter();
    defer b.end();
    widgets.text(c, label, .{ .size = th.font_size * 0.8, .color = ink });
}
