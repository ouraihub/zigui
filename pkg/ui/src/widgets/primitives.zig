//! Boxes styled by method chains, as GPUI's `div().flex().gap_2()`, and the first widgets.
//! Style methods come first, then children, then `end`:
//!
//!     const card = ui.div(c).column().p(16).gap(8).bg(c.theme.surface).rounded(8);
//!     defer card.end();
//!     ui.text(c, "Settings", .{});
//!     if (ui.button(c, "Save", .{}).clicked) save();
const std = @import("std");
const types = @import("../core/types.zig");
const context = @import("../frame/context.zig");
const text_mod = @import("../text/system.zig");
const input = @import("../core/input.zig");
const Context = context.Context;
const canvas_mod = @import("../frame/canvas.zig");
const Color = types.Color;

pub const Div = struct {
    c: *Context,
    index: u32,

    fn st(d: Div) *types.Style {
        return &d.c.node(d.index).style;
    }

    pub fn end(d: Div) void {
        d.c.end();
    }

    pub fn row(d: Div) Div {
        d.st().direction = .row;
        return d;
    }

    pub fn column(d: Div) Div {
        d.st().direction = .column;
        return d;
    }

    pub fn w(d: Div, v: f32) Div {
        d.st().width = .{ .px = v };
        return d;
    }

    pub fn h(d: Div, v: f32) Div {
        d.st().height = .{ .px = v };
        return d;
    }

    pub fn size(d: Div, width: f32, height: f32) Div {
        return d.w(width).h(height);
    }

    pub fn wFull(d: Div) Div {
        d.st().width = .fill;
        return d;
    }

    pub fn hFull(d: Div) Div {
        d.st().height = .fill;
        return d;
    }

    pub fn sizeFull(d: Div) Div {
        return d.wFull().hFull();
    }

    pub fn grow(d: Div, v: f32) Div {
        d.st().grow = v;
        return d;
    }

    pub fn shrink(d: Div, v: f32) Div {
        d.st().shrink = v;
        return d;
    }

    pub fn minW(d: Div, v: f32) Div {
        d.st().min_width = v;
        return d;
    }

    pub fn maxW(d: Div, v: f32) Div {
        d.st().max_width = v;
        return d;
    }

    pub fn minH(d: Div, v: f32) Div {
        d.st().min_height = v;
        return d;
    }

    pub fn maxH(d: Div, v: f32) Div {
        d.st().max_height = v;
        return d;
    }

    pub fn p(d: Div, v: f32) Div {
        d.st().padding = .all(v);
        return d;
    }

    pub fn px(d: Div, v: f32) Div {
        d.st().padding.left = v;
        d.st().padding.right = v;
        return d;
    }

    pub fn py(d: Div, v: f32) Div {
        d.st().padding.top = v;
        d.st().padding.bottom = v;
        return d;
    }

    pub fn gap(d: Div, v: f32) Div {
        d.st().gap = v;
        return d;
    }

    pub fn itemsStart(d: Div) Div {
        d.st().align_items = .start;
        return d;
    }

    pub fn itemsCenter(d: Div) Div {
        d.st().align_items = .center;
        return d;
    }

    pub fn itemsEnd(d: Div) Div {
        d.st().align_items = .end;
        return d;
    }

    pub fn justifyCenter(d: Div) Div {
        d.st().justify = .center;
        return d;
    }

    pub fn justifyEnd(d: Div) Div {
        d.st().justify = .end;
        return d;
    }

    pub fn justifyBetween(d: Div) Div {
        d.st().justify = .space_between;
        return d;
    }

    /// Children centered on both axes.
    pub fn center(d: Div) Div {
        return d.itemsCenter().justifyCenter();
    }

    pub fn bg(d: Div, color: Color) Div {
        d.st().background = color;
        return d;
    }

    pub fn border(d: Div, color: Color, width: f32) Div {
        d.st().border = color;
        d.st().border_width = width;
        return d;
    }

    pub fn rounded(d: Div, r: f32) Div {
        d.st().radius = r;
        return d;
    }

    pub fn shadow(d: Div, s: types.Shadow) Div {
        d.st().shadow = s;
        return d;
    }

    pub fn clip(d: Div) Div {
        d.st().clip = true;
        return d;
    }

    /// Lays children out at their full height and scrolls them with the wheel; clips them.
    pub fn scrollY(d: Div) Div {
        d.st().scroll = .y;
        return d;
    }

    /// Stays at the end when the previous offset was there. User scroll away wins
    /// unless the caller explicitly requests a reveal in this frame.
    pub fn scrollYFollowEnd(d: Div, reveal: bool) Div {
        d.st().scroll = .y;
        d.st().follow_scroll_end_y = true;
        d.st().reveal_scroll_end_y = reveal;
        return d;
    }

    pub fn scrollX(d: Div) Div {
        d.st().scroll = .x;
        return d;
    }

    pub fn scrollBoth(d: Div) Div {
        d.st().scroll = .both;
        return d;
    }

    pub fn absolute(d: Div, x: f32, y: f32) Div {
        d.st().absolute = true;
        d.st().offset = .{ .x = x, .y = y };
        return d;
    }

    pub fn overlay(d: Div) Div {
        d.st().layer = .overlay;
        return d;
    }

    /// Makes the box respond to the pointer and keyboard; see `frame.interact`.
    pub fn interact(d: Div, opts: @import("../frame/loop.zig").InteractOptions) input.Interaction {
        return d.c.interact(d.index, opts);
    }

    pub fn id(d: Div) types.Id {
        return d.c.node(d.index).id;
    }
};

/// Opens a box; close it with `end`.
pub fn div(c: *Context) Div {
    return .{ .c = c, .index = c.open(.{}) };
}

pub const TextOptions = struct {
    size: ?f32 = null,
    weight: ?text_mod.Weight = null,
    color: ?Color = null,
    wrap: bool = false,
    /// One line ending in "…" where it does not fit; ignored with `wrap`.
    truncate: bool = false,
    mono: bool = false,
    /// Omit to inherit; `.{}` selects the native default. `mono` bypasses the UI family.
    font: ?text_mod.Font = null,
};

/// Text in the current box. `str` must outlive the frame; use `textf` for formatted text.
pub fn text(c: *Context, str: []const u8, opts: TextOptions) void {
    var style = c.theme.textStyle(.{
        .size = opts.size,
        .weight = opts.weight,
        .mono = opts.mono,
        .font = opts.font,
    });
    style.wrap = opts.wrap;
    style.truncate = opts.truncate;
    const i = c.leaf(.{}, .{ .text = .{
        .str = str,
        .style = style,
        .color = opts.color orelse c.theme.text,
    } });
    c.node(i).name = str;
    c.node(i).semantic = .text;
}

/// Formatted text, its bytes in frame memory.
pub fn textf(c: *Context, opts: TextOptions, comptime fmt: []const u8, args: anytype) void {
    text(c, std.fmt.allocPrint(c.alloc(), fmt, args) catch context.oom(), opts);
}

/// A box that takes the free room on its parent's main axis.
pub fn spacer(c: *Context) void {
    _ = c.leaf(.{ .grow = 1 }, .none);
}

pub const ButtonVariant = enum { secondary, primary, ghost };

pub const ButtonOptions = struct {
    /// Stable identity when the displayed label can change.
    key: ?[]const u8 = null,
    /// Semantic name when the visible label needs more context.
    accessible_name: ?[]const u8 = null,
    /// Ellipsize the visible label if the parent gives the button less room.
    truncate: bool = false,
    /// Overrides the intrinsic padded height.
    height: ?f32 = null,
    pad_x: ?f32 = null,
    variant: ButtonVariant = .secondary,
    disabled: bool = false,
    selected: ?bool = null,
};

pub const Response = struct {
    clicked: bool,
    hovered: bool,
    pressed: bool,
    focused: bool,
};

/// The color for a control's state: pressed beats hovered beats rest.
fn pick(it: input.Interaction, rest: Color, hovered: Color, pressed: Color) Color {
    return if (it.pressed) pressed else if (it.hovered) hovered else rest;
}

pub fn button(c: *Context, label: []const u8, opts: ButtonOptions) Response {
    const m = c.theme.controls;
    c.key(opts.key orelse label);
    const b = div(c).row().center().px(opts.pad_x orelse m.button_pad_x).py(m.button_pad_y).rounded(c.theme.radius);
    if (opts.height) |height| _ = b.h(height);
    defer b.end();
    const it = b.interact(.{
        .name = opts.accessible_name orelse label,
        .focusable = !opts.disabled,
        .cursor = if (opts.disabled) .arrow else .hand,
    });
    c.node(b.index).semantic = .{ .button = .{ .disabled = opts.disabled, .selected = opts.selected } };
    const th = c.theme;
    const fill: ?Color, const fg: Color = switch (opts.variant) {
        .primary => .{ pick(it, th.accent, th.accent_hover, th.accent_pressed), th.accent_text },
        .secondary => .{ pick(it, th.surface, th.surface_hover, th.surface_pressed), th.text },
        .ghost => .{ if (it.hovered or it.pressed)
            pick(it, th.surface, th.surface_hover, th.surface_pressed)
        else
            null, th.text },
    };
    b.st().background = fill;
    if (opts.variant == .secondary) {
        b.st().border = th.border;
        b.st().border_width = m.stroke;
    }
    if (it.focused and !opts.disabled) {
        b.st().border = th.focus;
        b.st().border_width = m.focus_width;
    }
    text(c, label, .{ .color = if (opts.disabled) th.muted else fg, .truncate = opts.truncate });
    const enabled = !opts.disabled;
    return .{
        .clicked = it.clicked and enabled,
        .hovered = it.hovered and enabled,
        .pressed = it.pressed and enabled,
        .focused = it.focused,
    };
}

/// A box with a check mark and a label; clicking it flips `value`.
pub fn checkbox(c: *Context, label: []const u8, value: *bool) Response {
    c.key(label);
    const m = c.theme.controls;
    const r = div(c).row().itemsCenter().gap(m.gap);
    defer r.end();
    const it = r.interact(.{ .name = label });
    if (it.clicked) value.* = !value.*;
    const th = c.theme;
    const on = value.*;
    c.node(r.index).semantic = .{ .checkbox = on };
    const edge = if (it.focused) th.focus else if (on) th.accent else th.border;
    const fill = if (on) th.accent else if (it.hovered) th.surface_hover else th.background;
    const box = div(c).size(m.icon_size, m.icon_size).rounded(m.checkbox_radius).center()
        .border(edge, if (it.focused) m.focus_width else m.stroke).bg(fill);
    if (on) {
        // A tick from two strokes.
        const size = m.icon_size * 0.625;
        const cv = canvas_mod.canvas(c, .{ .width = .{ .px = size }, .height = .{ .px = size } });
        const tick = [_]types.Point{
            .{ .x = size * 0.1, .y = size * 0.5 },
            .{ .x = size * 0.4, .y = size * 0.8 },
            .{ .x = size * 0.9, .y = size * 0.2 },
        };
        cv.polyline(&tick, .{ .width = m.check_stroke, .color = th.accent_text });
    }
    box.end();
    text(c, label, .{});
    return .{
        .clicked = it.clicked,
        .hovered = it.hovered,
        .pressed = it.pressed,
        .focused = it.focused,
    };
}
