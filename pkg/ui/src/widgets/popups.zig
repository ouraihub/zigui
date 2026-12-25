//! Window-relative overlays, with light-dismiss menus and focus-scoped dialogs.
const math = @import("std").math;
const Context = @import("../frame/context.zig").Context;
const types = @import("../core/types.zig");
const widgets = @import("primitives.zig");
const Div = widgets.Div;
const div = widgets.div;

pub const Popup = struct {
    c: *Context,
    backdrop: Div,
    panel: Div,
    open: *bool,
    state: *Focus,

    /// Closes the popup and restores focus to its opener. End the build scope separately.
    pub fn dismiss(p: Popup) void {
        p.open.* = false;
        p.restore();
        p.c.changed = true;
    }

    /// Sets the panel's accessible name separately from its stable key. Borrowed for the frame.
    pub fn setName(p: Popup, name: []const u8) void {
        p.c.node(p.panel.index).name = name;
    }

    /// Closes the build scope after the caller has emitted the contents. Escape is handled
    /// here, after the contents, so a nested popup or list closes before its parent.
    pub fn end(p: Popup) void {
        const c = p.c;
        const escape = p.open.* and c.input.preedit == null and c.input.ime_commit == null and
            c.input.keyPressed(.escape, .{});
        p.panel.end();
        p.backdrop.end();
        if (escape) {
            p.dismiss();
            c.input.clearEvents();
        }
    }

    fn restore(p: Popup) void {
        p.c.focus = p.state.previous orelse 0;
        p.state.previous = null;
    }
};

const Focus = struct { previous: ?types.Id = null };

/// Opens a light-dismiss popup below an anchor from the preceding layout.
/// Call each frame, even when closed. Use a unique `key` among sibling overlays.
pub fn menu(c: *Context, key: []const u8, open: *bool, anchor: types.Id, size: types.Size) ?Popup {
    const r = c.rectOf(anchor) orelse return null;
    const bottom = r.y + r.h;
    const y = if (bottom + size.h <= c.size.h) bottom else r.y - size.h;
    return popup(c, key, open, .{ .x = r.x, .y = y }, size, 0, .menu, null);
}

/// Aligns the card's right edge to the anchor's right edge, above it when possible.
/// Falls below if there is more room there; clamps to the window either way.
/// The full window light-dismisses without click-through. Keyboard and UIA stay
/// inside the card, and dismissal restores the opener. Call even when closed.
pub fn menuAboveEnd(c: *Context, key: []const u8, open: *bool, anchor: types.Id, size: types.Size) ?Popup {
    const r = c.rectOf(anchor) orelse {
        open.* = false;
        return popup(c, key, open, .{}, size, 0, .scoped, anchor);
    };
    const below = r.y + r.h;
    const top = if (size.h <= r.y or r.y >= c.size.h - below) r.y - size.h else below;
    return popup(c, key, open, .{ .x = r.x + r.w - size.w, .y = top }, size, 0, .scoped, anchor);
}

/// Anchors a menu below a toolbar, leaving the toolbar above it interactive.
/// `anchor` is in window coordinates; only the area below its bottom light-dismisses.
pub fn menuBelow(c: *Context, key: []const u8, open: *bool, anchor: types.Rect, size: types.Size) ?Popup {
    const top = math.clamp(anchor.y + anchor.h, 0, c.size.h);
    return popup(c, key, open, .{ .x = anchor.x }, size, top, .menu, null);
}

/// Opens a focus-scoped menu at a pointer or keyboard anchor in window coordinates.
pub fn contextMenu(c: *Context, key: []const u8, open: *bool, anchor: types.Id, pos: types.Point, size: types.Size) ?Popup {
    return popup(c, key, open, pos, size, 0, .scoped, anchor);
}

/// Opens a centered modal; Tab stays inside, Escape or an outside click dismisses it.
/// Call each frame, even when `open` is false. Only one active dialog/menu per window.
pub fn dialog(c: *Context, key: []const u8, open: *bool, size: types.Size) ?Popup {
    return popup(c, key, open, .{
        .x = (c.size.w - size.w) / 2,
        .y = (c.size.h - size.h) / 2,
    }, size, 0, .dialog, null);
}

/// A centered modal that preserves drafts on backdrop clicks; Escape still dismisses it.
pub fn fixedDialog(c: *Context, key: []const u8, open: *bool, size: types.Size) ?Popup {
    return popup(c, key, open, .{
        .x = (c.size.w - size.w) / 2,
        .y = (c.size.h - size.h) / 2,
    }, size, 0, .fixed_dialog, null);
}

/// A focus-scoped command picker centered horizontally near the top of its window.
pub fn commandDialog(c: *Context, key: []const u8, open: *bool, size: types.Size) ?Popup {
    return popup(c, key, open, .{ .x = (c.size.w - size.w) / 2, .y = 80 }, size, 0, .scoped, null);
}

fn popup(
    c: *Context,
    key: []const u8,
    open: *bool,
    pos: types.Point,
    size: types.Size,
    top: f32,
    mode: enum { menu, scoped, dialog, fixed_dialog },
    opener: ?types.Id,
) ?Popup {
    c.key(key);
    const bounds: types.Size = .{ .w = c.size.w, .h = c.size.h - top };
    const backdrop = windowBox(c, .{ .y = top }, bounds);
    const state = c.useState(Focus, backdrop.id());
    if (!open.*) {
        if (state.previous) |previous| {
            c.focus = previous;
            state.previous = null;
        }
        backdrop.end();
        return null;
    }
    if (state.previous == null) {
        state.previous = opener orelse c.focus;
        c.focus = 0;
    }
    if (mode == .dialog or mode == .fixed_dialog) _ = backdrop.bg(types.Color.black.withAlpha(0.35));
    c.node(backdrop.index).modal_scope = mode != .menu;
    c.node(backdrop.index).focus_scope = true;
    const outside = backdrop.interact(.{ .focusable = false, .preserve_focus = opener != null, .cursor = .arrow });
    const m = c.theme.controls;
    const panel = div(c).absolute(fit(pos.x, size.w, bounds.w), fit(pos.y, size.h, bounds.h))
        .size(@min(size.w, bounds.w), @min(size.h, bounds.h)).p(m.gap).gap(m.gap)
        .bg(c.theme.surface).rounded(c.theme.radius).border(c.theme.border, m.stroke).clip();
    c.node(panel.index).name = key;
    c.node(panel.index).semantic = .group;
    _ = panel.interact(.{ .focusable = false, .preserve_focus = opener != null, .cursor = .arrow });
    const p: Popup = .{ .c = c, .backdrop = backdrop, .panel = panel, .open = open, .state = state };
    if (outside.clicked and mode != .fixed_dialog) {
        p.dismiss();
        p.end();
        return null;
    }
    return p;
}

/// Shows a passive label next to a hovered or keyboard-focused anchor.
pub fn tooltip(c: *Context, anchor: types.Id, label: []const u8) void {
    if (anchor == 0 or (c.hot != anchor and c.focus != anchor)) return;
    const r = c.rectOf(anchor) orelse return;
    const size = labelSize(c, label);
    const bottom = r.y + r.h;
    const y = if (bottom + size.h <= c.size.h) bottom else r.y - size.h;
    labelAt(c, label, .{ .x = r.x, .y = y }, size);
}

/// One passive notification, with a borrowed label. The owner supplies monotonic time.
pub const Toast = struct {
    label: []const u8 = "",
    until_ms: u64 = 0,

    /// Replaces the current toast. Keep `label` alive until expiry or replacement.
    pub fn show(t: *Toast, label: []const u8, now_ms: u64, duration_ms: u64) void {
        t.* = .{ .label = label, .until_ms = now_ms +| duration_ms };
    }

    /// Draws at bottom right and requests frames only while visible.
    pub fn view(t: *const Toast, c: *Context, now_ms: u64) void {
        if (now_ms >= t.until_ms) return;
        const size = labelSize(c, t.label);
        const gap = c.theme.controls.gap;
        labelAt(c, t.label, .{ .x = c.size.w - size.w - gap, .y = c.size.h - size.h - gap }, size);
        if (c.theme.reduce_motion) {
            const delay: u32 = @intCast(@min(t.until_ms - now_ms, math.maxInt(u32)));
            c.frame_after_ms = @min(c.frame_after_ms orelse delay, delay);
        } else c.animate();
    }
};

fn labelSize(c: *Context, label: []const u8) types.Size {
    const style = c.theme.textStyle(.{});
    const pad = 2 * c.theme.controls.gap;
    return .{
        .w = @min(c.size.w, c.text.width(label, style) + pad),
        .h = @min(c.size.h, c.text.lineHeight(style) + pad),
    };
}

fn labelAt(c: *Context, label: []const u8, pos: types.Point, size: types.Size) void {
    const box = windowBox(c, .{
        .x = fit(pos.x, size.w, c.size.w),
        .y = fit(pos.y, size.h, c.size.h),
    }, size);
    defer box.end();
    const m = c.theme.controls;
    _ = box.p(m.gap).bg(c.theme.surface).border(c.theme.border, m.stroke)
        .rounded(c.theme.radius).clip();
    widgets.text(c, label, .{ .truncate = true });
}

// Internal window-relative placement shared with the non-modal completion card.
pub fn windowBox(c: *Context, pos: types.Point, size: types.Size) Div {
    const b = div(c).absolute(pos.x, pos.y).overlay().size(size.w, size.h);
    c.node(b.index).window_relative = true;
    return b;
}

fn fit(pos: f32, extent: f32, bound: f32) f32 {
    return math.clamp(pos, 0, @max(0, bound - extent));
}
