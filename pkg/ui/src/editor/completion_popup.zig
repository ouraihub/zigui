//! Non-modal suggestions anchored above the editor, without taking its keyboard focus.
const std = @import("std");
const Context = @import("../frame/context.zig").Context;
const types = @import("../core/types.zig");
const widgets = @import("../widgets/primitives.zig");
const field_mod = @import("text_field.zig");
const popups = @import("../widgets/popups.zig");
const list_mod = @import("../widgets/containers.zig");

pub const Item = struct {
    /// Stable identity, independent of the display name and result order.
    key: []const u8,
    label: []const u8,
    insert: []const u8 = "",
    detail: []const u8 = "",
    documentation: []const u8 = "",
    kind: ?u8 = null,
};

pub const State = struct {
    selected: ?u64 = null,
    anchor_rect: ?types.Rect = null,
    scrollbar: enum { always, hover, never } = .always,
    detail_right: bool = false,
    show_kind: bool = false,
};

/// Draw suggestions against an explicit caret rectangle.
pub fn drawAt(
    c: *Context,
    key: []const u8,
    name: []const u8,
    empty: []const u8,
    anchor: types.Id,
    rect: types.Rect,
    field: field_mod.Response,
    items: []const Item,
    state: *State,
) ?usize {
    state.anchor_rect = rect;
    return draw(c, key, name, empty, anchor, field, items, state);
}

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
    const field_rect = c.rectOf(anchor) orelse {
        c.changed = true;
        return null;
    };
    const caret = state.anchor_rect;
    state.anchor_rect = null;
    const rect = caret orelse field_rect;
    c.completion_anchor = .{ .id = anchor, .rect = field_rect };
    const m = c.theme.controls;
    const row_h = @max(24, c.text.lineHeight(.{ .size = c.theme.font_size }) + 2 * m.inset);
    const gap = 2 * m.inset + 2 * m.gap;
    const above = rect.y - gap;
    const below = c.size.h - (rect.y + rect.h) - gap;
    const wanted = row_h * @as(f32, @floatFromInt(@min(8, @max(1, items.len))));
    const put_above = caret == null or above >= wanted or above >= below;
    const has_docs = for (items) |item| {
        if (item.documentation.len != 0) break true;
    } else false;
    const doc_h = if (caret != null and has_docs) row_h * 2 else 0;
    const available = if (put_above) above else below;
    const docs = if (available >= row_h + doc_h) doc_h else 0;
    const height = @min(wanted, available - docs);
    const width = @min(if (caret == null) rect.w else 380, c.size.w);
    if (height <= 0 or width <= 0) return null;
    const box_height = height + docs + 2 * m.gap;
    const x = std.math.clamp(rect.x, 0, c.size.w - width);
    const y = if (put_above) rect.y - box_height - 2 * m.inset else rect.y + rect.h + 2 * m.inset;
    c.key(key);
    const card = popups.windowBox(c, .{ .x = x, .y = y }, .{ .w = width, .h = box_height });
    defer card.end();
    _ = card.p(m.gap).rounded(c.theme.radius).bg(c.theme.surface).border(c.theme.border, m.stroke).clip();
    const card_hit = card.interact(.{ .name = name, .focusable = false, .preserve_focus = true, .cursor = .arrow });
    c.node(card.index).semantic = .group;
    if (items.len == 0) {
        widgets.text(c, empty, .{ .color = c.theme.muted, .truncate = true });
        return null;
    }
    c.completion_owner = field.id;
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
    if (docs > 0) {
        const help = widgets.div(c).wFull().h(docs).clip();
        defer help.end();
        widgets.text(c, items[current].documentation, .{ .color = c.theme.muted, .wrap = true });
    }
    const list = list_mod.virtualListReveal(c, "suggestion-list", items.len, row_h, height, reveal);
    defer list.endWithScrollbar(switch (state.scrollbar) {
        .always => true,
        .never => false,
        .hover => card_hit.hovered,
    });
    for (items[list.first..list.stop], list.first..) |item, i| {
        c.key(item.key);
        const row = widgets.div(c).wFull().h(row_h).shrink(0).px(m.gap).justifyCenter().rounded(c.theme.radius).clip();
        defer row.end();
        const hit = row.interact(.{ .name = item.label, .focusable = false, .preserve_focus = true });
        c.node(row.index).semantic = .{ .button = .{ .selected = i == current } };
        if (i == current or hit.hovered) _ = row.bg(c.theme.surface_hover);
        const line = widgets.div(c).row().wFull().itemsCenter().gap(m.gap);
        defer line.end();
        if (state.show_kind) if (item.kind) |kind| {
            if (kind > 0 and kind <= kind_symbols.len) widgets.text(c, kind_symbols[kind - 1], .{ .color = c.theme.accent });
        };
        widgets.text(c, item.label, .{ .truncate = true });
        if (item.detail.len != 0) {
            if (state.detail_right) widgets.spacer(c);
            widgets.text(c, item.detail, .{ .color = c.theme.muted, .truncate = true });
        }
        if (hit.clicked) return i;
    }
    return null;
}

const kind_symbols = [_][]const u8{ "≡", "ƒ", "ƒ", "⊕", "·", "𝑥", "◇", "◇", "▦", "·", "·", "≔", "≡", "⌘", "≡", "●", "▤", "▰", "·", "◆", "≔", "◇", "⚡", "±", "𝑇" };

fn identity(item: Item) u64 {
    return std.hash.Wyhash.hash(0, item.key);
}
