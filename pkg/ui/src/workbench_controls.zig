//! Compact workbench controls: icon-only buttons, document tabs, and dock splitters.
const std = @import("std");
const Context = @import("context.zig").Context;
const input = @import("input.zig");
const media = @import("media.zig");
const widgets = @import("widgets.zig");
const drawing = @import("canvas.zig");
const svg_icon = @import("svg_icon.zig");

pub const IconButtonOptions = struct {
    selected: ?bool = null,
    size: f32 = 32,
    icon_size: ?f32 = null,
    disabled: bool = false,
    /// Draw this SVG through a caller-owned cache, with `kind` as the fallback.
    svg: ?struct { cache: *svg_icon.SvgCache, source: []const u8 } = null,
};

pub const Axis = enum { x, y };

pub const SplitterOptions = struct {
    axis: Axis,
    sign: f32,
    min: f32,
    max: f32,
    grip: f32,
};

const SplitterState = struct {
    start: f32 = 0,
    extent: f32 = 0,
};

/// Interaction and stable identity; the ID can anchor a popup.
pub const IconButtonResponse = struct {
    id: @import("types.zig").Id,
    clicked: bool,
    hovered: bool,
    pressed: bool,
    focused: bool,
};

/// An icon-only button. `label` is both its accessible name and its tester name.
pub fn iconButton(
    c: *Context,
    key: []const u8,
    label: []const u8,
    kind: media.Icon,
    opts: IconButtonOptions,
) IconButtonResponse {
    const th = c.theme;
    const m = th.controls;
    c.key(key);
    const b = widgets.div(c).size(opts.size, opts.size).center().rounded(th.radius);
    defer b.end();
    const it = b.interact(.{
        .name = label,
        .cursor = if (opts.disabled) .arrow else .hand,
        .focusable = !opts.disabled,
    });
    c.node(b.index).semantic = .{ .button = .{
        .selected = opts.selected,
        .disabled = opts.disabled,
    } };
    c.node(b.index).style.background = if (opts.selected orelse false)
        th.tab_selected_background orelse th.surface_pressed
    else if (!opts.disabled and (it.hovered or it.pressed))
        pick(it, th.surface, th.surface_hover, th.surface_pressed)
    else
        null;
    if (it.focused and !opts.disabled) {
        c.node(b.index).style.border = th.focus;
        c.node(b.index).style.border_width = m.focus_width;
    }
    const ink = if (opts.disabled) th.muted else th.text;
    if (opts.svg) |asset| {
        svg_icon.svgIcon(c, asset.cache, asset.source, kind, .{ .tint = ink, .size = opts.icon_size });
    } else media.iconColorSized(c, kind, null, ink, opts.icon_size orelse m.icon_size);
    return .{
        .id = it.id,
        .clicked = it.clicked and !opts.disabled,
        .hovered = it.hovered and !opts.disabled,
        .pressed = it.pressed and !opts.disabled,
        .focused = it.focused and !opts.disabled,
    };
}

/// A compact text tab with a stable key and selected semantic state.
pub fn tabButton(c: *Context, key: []const u8, label: []const u8, selected: bool) widgets.Response {
    const tab = tabContent(c, key, label, selected);
    defer tab.box.end();
    widgets.text(c, label, .{ .truncate = true });
    return tab.response;
}

/// Opens an accessible tab for custom contents. End the returned box after adding children.
pub fn tabContent(
    c: *Context,
    key: []const u8,
    label: []const u8,
    selected: bool,
) struct { box: widgets.Div, response: widgets.Response } {
    const th = c.theme;
    const m = th.controls;
    c.key(key);
    const b = widgets.div(c).row().center().gap(m.gap).px(m.button_pad_x)
        .py(m.button_pad_y).rounded(th.radius);
    const it = b.interact(.{ .name = label, .cursor = .hand });
    c.node(b.index).semantic = .{ .button = .{ .selected = selected } };
    c.node(b.index).style.background = if (selected)
        th.tab_selected_background orelse th.surface
    else if (it.hovered or it.pressed)
        pick(it, th.surface, th.surface_hover, th.surface_pressed)
    else
        null;
    if (it.focused) {
        c.node(b.index).style.border = th.focus;
        c.node(b.index).style.border_width = m.focus_width;
    }
    return .{ .box = b, .response = .{
        .clicked = it.clicked,
        .hovered = it.hovered,
        .pressed = it.pressed,
        .focused = it.focused,
    } };
}

/// A draggable dock splitter. `extent` is changed by dragging or 16-point arrow steps.
pub fn splitter(
    c: *Context,
    key: []const u8,
    label: []const u8,
    extent: *f32,
    opts: SplitterOptions,
) void {
    c.key(key);
    const b = @import("widgets.zig").div(c);
    defer b.end();
    _ = if (opts.axis == .y) b.wFull().h(opts.grip) else b.w(opts.grip).hFull();
    const it = b.interact(.{
        .name = label,
        .cursor = if (opts.axis == .y) .resize_ns else .resize_ew,
    });
    c.node(b.index).semantic = .separator;
    const state = c.useState(SplitterState, it.id);
    const min = @min(opts.max, opts.min);
    if (c.active == it.id or c.released_active == it.id) {
        const axis = if (opts.axis == .y) c.input.pointer.y else c.input.pointer.x;
        if (c.input.pressed) state.* = .{ .start = axis, .extent = @min(extent.*, opts.max) };
        const delta = opts.sign * (axis - state.start);
        if (delta != 0) {
            const next = std.math.clamp(state.extent + delta, min, opts.max);
            if (extent.* != next) {
                extent.* = next;
                c.changed = true;
            }
        }
    }
    if (it.focused) {
        const forward: input.Key = if (opts.axis == .y) .down else .right;
        const backward: input.Key = if (opts.axis == .y) .up else .left;
        const delta: f32 = if (c.input.keyPressed(forward, .{})) 16 else if (c.input.keyPressed(backward, .{})) -16 else 0;
        if (delta != 0) {
            extent.* = std.math.clamp(@min(extent.*, opts.max) + opts.sign * delta, min, opts.max);
            c.changed = true;
        }
    }

    const color = if (it.focused or it.pressed) c.theme.focus else if (it.hovered) c.theme.accent else c.theme.border;
    const width = if (it.focused) c.theme.controls.focus_width else c.theme.controls.stroke;
    const cv = drawing.canvas(c, if (opts.axis == .y)
        .{ .width = .fill, .height = .{ .px = opts.grip } }
    else
        .{ .width = .{ .px = opts.grip }, .height = .fill });
    if (opts.axis == .y) {
        cv.line(.{ .x = 0, .y = opts.grip / 2 }, .{ .x = cv.size.w, .y = opts.grip / 2 }, .{ .width = width, .color = color });
    } else {
        cv.line(.{ .x = opts.grip / 2, .y = 0 }, .{ .x = opts.grip / 2, .y = cv.size.h }, .{ .width = width, .color = color });
    }
}

fn pick(it: input.Interaction, rest: @import("types.zig").Color, hovered: @import("types.zig").Color, pressed: @import("types.zig").Color) @import("types.zig").Color {
    return if (it.pressed) pressed else if (it.hovered) hovered else rest;
}
