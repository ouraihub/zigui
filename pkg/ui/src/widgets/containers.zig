//! Scrolling with draggable scrollbars and fixed-height virtual rows.
const std = @import("std");
const context = @import("../frame/context.zig");
const types = @import("../core/types.zig");
const div = @import("primitives.zig").div;

pub const ScrollArea = struct {
    row: @import("primitives.zig").Div,
    viewport: @import("primitives.zig").Div,
    height: f32,

    /// Moves the viewport in logical points. The last layout supplies the scroll bounds.
    pub fn scrollBy(area: ScrollArea, dy: f32) void {
        const c = area.viewport.c;
        const state = c.useState(context.ScrollState, area.viewport.id());
        const next = std.math.clamp(state.offset.y + dy, 0, state.max.y);
        if (next == state.offset.y) return;
        state.offset.y = next;
        c.changed = true;
    }

    /// Close the content and its sibling scrollbar. Call once after emitting the children.
    pub fn end(area: ScrollArea) void {
        area.endWithScrollbar(true);
    }

    /// Emits the horizontal track immediately after closing this horizontal viewport.
    /// Reserve `controls.gap` below the viewport when supplying this track.
    pub fn horizontalScrollbar(area: ScrollArea, show: bool, label: []const u8) void {
        const c = area.viewport.c;
        const id = area.viewport.id();
        const state = c.useState(context.ScrollState, id);
        state.has_horizontal_bar = true;
        const old = state.horizontal_thumb;
        const dragging = old != 0 and (c.active == old or c.released_active == old);
        state.horizontal_thumb = 0;
        if (!show and !dragging) return;
        const rect = c.rectOf(id) orelse return;
        const width = rect.w;
        const max = state.max.x;
        if (max <= 0 or width <= 0) return;
        const m = c.theme.controls;
        const size = std.math.clamp(width / (1 + max / width), @min(width, m.toggle_height), width);
        const travel = width - size;
        if (travel <= 0) return;
        if (dragging) if (c.rectOf(old)) |thumb| {
            if (c.input.pressed) state.horizontal_grab = c.input.pointer.x - thumb.x;
            state.offset.x = std.math.clamp((c.input.pointer.x - state.horizontal_grab - rect.x) / travel, 0, 1) * max;
        };
        c.keyInt(id);
        const track = div(c).size(width, m.gap).shrink(0);
        defer track.end();
        const thumb = div(c).absolute(travel * state.offset.x / max, 0).size(size, m.gap).rounded(m.gap / 2);
        defer thumb.end();
        const it = thumb.interact(.{ .name = label, .focusable = false, .preserve_focus = true, .cursor = .resize_ew });
        c.node(thumb.index).semantic = .group;
        state.horizontal_thumb = it.id;
        _ = thumb.bg(if (dragging) c.theme.accent else c.theme.muted);
    }

    pub fn endWithScrollbar(area: ScrollArea, show: bool) void {
        const c = area.viewport.c;
        const state = c.useState(context.ScrollState, area.viewport.id());
        area.viewport.end();
        defer area.row.end();
        if (!show and (state.thumb == 0 or c.active != state.thumb)) {
            state.thumb = 0;
            return;
        }
        const m = c.theme.controls;
        const track = div(c).size(m.gap, area.height);
        c.node(track.index).name = "Scroll track";
        defer track.end();
        state.thumb = 0;
        const max = state.max.y;
        if (max <= 0 or area.height <= 0) return;
        const thumb_h = std.math.clamp(
            area.height / (1 + max / area.height),
            @min(area.height, m.toggle_height),
            area.height,
        );
        const travel = area.height - thumb_h;
        if (travel <= 0) return;
        const thumb = div(c).absolute(0, travel * state.offset.y / max)
            .size(m.gap, thumb_h).rounded(m.gap / 2);
        defer thumb.end();
        const it = thumb.interact(.{
            .name = "Scroll thumb",
            .focusable = false,
            .preserve_focus = true,
            .cursor = .resize_ns,
        });
        state.thumb = it.id;
        _ = thumb.bg(if (c.active == it.id) c.theme.accent else c.theme.muted);
    }
};

/// Opens a wheel-scrollable viewport. The caller emits children, then calls `end`.
/// `height` is the viewport height in logical points; inertia is not applied.
pub fn scrollArea(c: *context.Context, label: []const u8, height: f32) ScrollArea {
    c.key(label);
    const visible = if (std.math.isFinite(height)) @max(0, height) else 0;
    const row = div(c).row().wFull().h(visible);
    const viewport = div(c).scrollY().h(visible).grow(1).shrink(1);
    _ = viewport.w(0);
    const state = c.useState(context.ScrollState, viewport.id());
    state.has_bar = true;
    c.node(viewport.index).name = label;
    c.node(viewport.index).semantic = .group;

    // Previous layout contains the thumb hit box. Use the same geometry as end().
    const old = state.thumb;
    if (old != 0 and (c.active == old or c.released_active == old)) {
        if (c.rectOf(old)) |thumb| {
            if (c.input.pressed) state.drag_from = c.input.pointer.y - thumb.y;
            const travel = visible - thumb.h;
            if (travel > 0) if (c.rectOf(viewport.id())) |rect| {
                const ratio = (c.input.pointer.y - state.drag_from - rect.y) / travel;
                state.offset.y = std.math.clamp(ratio, 0, 1) * state.max.y;
            };
        }
    }
    return .{ .row = row, .viewport = viewport, .height = visible };
}

/// The current vertical offset, clamped to the last layout's range. For lists with mixed row heights.
pub fn scrollOffset(c: *context.Context, area: ScrollArea) f32 {
    const state = c.useState(context.ScrollState, area.viewport.id());
    return @min(state.offset.y, state.max.y);
}

pub const VirtualList = struct {
    area: ScrollArea,
    first: usize,
    stop: usize,
    remaining: f32,
    first_row: usize = 0,

    /// Emits the spacer below the last visible row and closes the list.
    pub fn end(list: VirtualList) void {
        list.endWithScrollbar(true);
    }

    pub fn endWithScrollbar(list: VirtualList, show: bool) void {
        const c = list.area.viewport.c;
        // Rows are direct children of the viewport, between its generated spacers.
        if (list.first_row != 0 and list.first_row < c.nodes.items.len) {
            var index: u32 = @intCast(list.first_row);
            while (index != context.none) : (index = c.node(index).next) {
                const row = c.node(index);
                if (row.semantic == .none or row.semantic == .text) row.semantic = .list_item;
            }
        }
        if (list.remaining > 0) div(list.area.viewport.c).h(list.remaining).end();
        list.area.endWithScrollbar(show);
    }
};

pub const ListReveal = struct {
    index: usize,
    alignment: Alignment = .minimum,

    pub const Alignment = enum { center, minimum, top, preserve };

    fn offset(self: ListReveal, current: f32, row_height: f32, viewport: f32, max: f32) f32 {
        const top = @as(f32, @floatFromInt(self.index)) * row_height;
        const centered = top - (viewport - row_height) / 2;
        return std.math.clamp(switch (self.alignment) {
            .center => centered,
            .top => top,
            .preserve => if (top >= current and top + row_height <= current + viewport) current else centered,
            .minimum => if (top < current or row_height >= viewport) top else @max(current, top + row_height - viewport),
        }, 0, max);
    }
};

/// Only emit rows in [first, stop), each `row_height` tall. Give each a stable data key.
/// Invalid geometry produces an empty viewport. The visible range includes one spare row.
pub fn virtualList(
    c: *context.Context,
    label: []const u8,
    count: usize,
    row_height: f32,
    height: f32,
) VirtualList {
    return virtualListReveal(c, label, count, row_height, height, null);
}

/// Like `virtualList`, but reveals a requested row before deciding which rows to build.
/// Pass an index on navigation or filter changes, not every frame, to allow manual scroll.
pub fn virtualListReveal(
    c: *context.Context,
    label: []const u8,
    count: usize,
    row_height: f32,
    height: f32,
    reveal: ?usize,
) VirtualList {
    return virtualListScroll(c, label, count, row_height, height, if (reveal) |index| .{ .index = index } else null);
}

pub fn virtualListScroll(
    c: *context.Context,
    label: []const u8,
    count: usize,
    row_height: f32,
    height: f32,
    reveal: ?ListReveal,
) VirtualList {
    const area = scrollArea(c, label, height);
    c.node(area.viewport.index).semantic = .list;
    const total = @as(f32, @floatFromInt(count)) * row_height;
    if (!(row_height > 0) or !std.math.isFinite(total) or area.height <= 0) {
        return .{ .area = area, .first = 0, .stop = 0, .remaining = 0 };
    }
    const state = c.useState(context.ScrollState, area.viewport.id());
    const max = @max(0, total - area.height);
    var offset = @min(state.offset.y, max);
    if (reveal) |request| if (request.index < count) {
        offset = request.offset(offset, row_height, area.height, max);
        state.offset.y = offset;
    };
    const first = rowIndex(@floor(offset / row_height), count);
    const stop = rowIndex(@ceil((offset + area.height) / row_height) + 1, count);
    const above = @as(f32, @floatFromInt(first)) * row_height;
    if (above > 0) div(c).h(above).end();
    return .{
        .area = area,
        .first = first,
        .stop = stop,
        .first_row = c.nodes.items.len,
        .remaining = @as(f32, @floatFromInt(count - stop)) * row_height,
    };
}

fn rowIndex(value: f32, count: usize) usize {
    return if (value >= @as(f32, @floatFromInt(count))) count else @intFromFloat(value);
}

test "list reveal aligns and clamps a navigation target" {
    const t = std.testing;
    for ([_]struct { ListReveal.Alignment, f32 }{ .{ .center, 160 }, .{ .minimum, 120 }, .{ .top, 200 }, .{ .preserve, 160 } }) |case| {
        const request: ListReveal = .{ .index = 10, .alignment = case[0] };
        try t.expectEqual(case[1], request.offset(40, 20, 100, 300));
    }
    try t.expectEqual(@as(f32, 160), (ListReveal{ .index = 9, .alignment = .preserve }).offset(160, 20, 100, 300));
    try t.expectEqual(@as(f32, 300), (ListReveal{ .index = 19, .alignment = .top }).offset(40, 20, 100, 300));
    try t.expectEqual(@as(f32, 0), (ListReveal{ .index = 0, .alignment = .center }).offset(40, 20, 100, 300));
}
