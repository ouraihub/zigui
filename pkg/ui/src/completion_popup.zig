//! Non-modal suggestions anchored above the editor, without taking its keyboard focus.
const std = @import("std");
const Context = @import("context.zig").Context;
const types = @import("types.zig");
const widgets = @import("widgets.zig");
const field_mod = @import("text_field.zig");
const list_mod = @import("containers.zig");

pub const Item = struct {
    /// Stable identity, independent of the display name and result order.
    key: []const u8,
    label: []const u8,
};

pub const State = struct { selected: ?u64 = null };

/// Draws suggestions and returns the accepted index. Strings are borrowed only for
/// the frame. Pass a fresh state for a new query; the owner handles dismissal.
pub fn draw(
    c: *Context,
    key: []const u8,
    name: []const u8,
    empty: []const u8,
    anchor: types.Id,
    field: field_mod.Response,
    items: []const Item,
    state: *State,
) ?usize {
    if (field.selection == null or field.composing or !c.window_active) return null;
    const rect = c.rectOf(anchor) orelse {
        c.changed = true;
        return null;
    };
    c.completion_anchor = .{ .id = anchor, .rect = rect };
    const m = c.theme.controls;
    const row_h = @max(24, c.text.lineHeight(.{ .size = c.theme.font_size }) + 2 * m.inset);
    const height = @min(
        row_h * @as(f32, @floatFromInt(@min(8, @max(1, items.len)))),
        rect.y - 2 * m.inset - 2 * m.gap,
    );
    const width = @min(rect.w, c.size.w);
    if (height <= 0 or width <= 0) return null;
    const box_height = height + 2 * m.gap;
    const x = std.math.clamp(rect.x, 0, c.size.w - width);
    const y = rect.y - box_height - 2 * m.inset;
    c.key(key);
    const card = @import("popups.zig").windowBox(c, .{ .x = x, .y = y }, .{ .w = width, .h = box_height });
    defer card.end();
    _ = card.p(m.gap).rounded(c.theme.radius).bg(c.theme.surface).border(c.theme.border, m.stroke).clip();
    _ = card.interact(.{ .name = name, .focusable = false, .preserve_focus = true, .cursor = .arrow });
    c.node(card.index).semantic = .group;
    c.completion_owner = field.id;
    if (items.len == 0) {
        widgets.text(c, empty, .{ .color = c.theme.muted, .truncate = true });
        return null;
    }

    var current: usize = 0;
    if (state.selected) |previous| for (items, 0..) |item, i| {
        if (identity(item) == previous) {
            current = i;
            break;
        }
    };
    current = switch (field.completion orelse .dismiss) {
        .up => (current + items.len - 1) % items.len,
        .down => (current + 1) % items.len,
        .accept => return current,
        .dismiss => current,
    };
    const next = identity(items[current]);
    const reveal = if (next != state.selected) current else null;
    state.selected = next;
    const list = list_mod.virtualListReveal(c, "suggestion-list", items.len, row_h, height, reveal);
    defer list.end();
    for (items[list.first..list.stop], list.first..) |item, i| {
        c.key(item.key);
        const row = widgets.div(c).wFull().h(row_h).shrink(0).px(m.gap).justifyCenter().rounded(c.theme.radius).clip();
        defer row.end();
        const hit = row.interact(.{ .name = item.label, .focusable = false, .preserve_focus = true });
        c.node(row.index).semantic = .{ .button = .{ .selected = i == current } };
        if (i == current or hit.hovered) _ = row.bg(c.theme.surface_hover);
        widgets.text(c, item.label, .{ .truncate = true });
        if (hit.clicked) return i;
    }
    return null;
}

fn identity(item: Item) u64 {
    return std.hash.Wyhash.hash(0, item.key);
}
