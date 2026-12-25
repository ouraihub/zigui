//! Flexbox layout in two passes, after nanoui's `layout.zig` and CSS: `measure` sizes boxes
//! from their content, bottom up; `arrange` places them top down, sharing free room among
//! boxes that grow and a shortfall among boxes that shrink. A box whose height depends on its
//! width (wrapping text, or a box holding some) is measured again at the width it gets.
const std = @import("std");
const types = @import("../core/types.zig");
const context = @import("context.zig");
const text_mod = @import("../text/system.zig");
const Context = context.Context;
const Node = context.Node;
const none = context.none;
const Direction = types.Direction;
const Size = types.Size;

const inf = std.math.inf(f32);
/// Widths closer than this are the same width: no second measure.
const epsilon = 0.01;

pub fn run(c: *Context) void {
    c.rects.clearRetainingCapacity();
    _ = measure(c, 0, c.size.w);
    arrange(c, 0, .{ .w = c.size.w, .h = c.size.h });
}

fn mainOf(d: Direction, s: Size) f32 {
    return if (d == .row) s.w else s.h;
}

fn crossOf(d: Direction, s: Size) f32 {
    return if (d == .row) s.h else s.w;
}

fn sizeOf(d: Direction, main: f32, cross: f32) Size {
    return if (d == .row) .{ .w = main, .h = cross } else .{ .w = cross, .h = main };
}

fn mainLen(d: Direction, st: types.Style) types.Length {
    return if (d == .row) st.width else st.height;
}

fn crossLen(d: Direction, st: types.Style) types.Length {
    return if (d == .row) st.height else st.width;
}

fn clampW(st: types.Style, w: f32) f32 {
    return @max(st.min_width, @min(w, st.max_width));
}

fn clampH(st: types.Style, h: f32) f32 {
    return @max(st.min_height, @min(h, st.max_height));
}

fn clampMain(d: Direction, st: types.Style, v: f32) f32 {
    return if (d == .row) clampW(st, v) else clampH(st, v);
}

fn clampCross(d: Direction, st: types.Style, v: f32) f32 {
    return if (d == .row) clampH(st, v) else clampW(st, v);
}

/// Sizes box `index` and its children when it may be at most `avail_w` wide.
pub fn measure(c: *Context, index: u32, avail_w: f32) Size {
    const st = c.node(index).style;
    const box_w = clampW(st, switch (st.width) {
        .px => |v| v,
        else => avail_w,
    });
    const inner_w = @max(0, box_w - st.padding.horizontal());
    var content: Size = .{};
    var flexible = false;
    switch (c.node(index).content) {
        .text => |*t| {
            const max = if (t.style.wrap) inner_w else inf;
            const lines = c.text.wrap(c.alloc(), t.str, t.style, max) catch context.oom();
            if (t.style.truncate and !t.style.wrap) for (lines) |*l| {
                l.* = text_mod.truncate(c.text, t.str, t.style, l.*, inner_w);
            };
            t.lines = lines;
            for (t.lines) |l| content.w = @max(content.w, l.width);
            content.h = c.text.lineHeight(t.style) * @as(f32, @floatFromInt(t.lines.len));
            // Its lines depend on the width it gets: measured again, and it shrinks in a row.
            flexible = t.style.wrap or t.style.truncate;
        },
        .canvas => {},
        .image => |img| content = .{ .w = @floatFromInt(img.w), .h = @floatFromInt(img.h) },
        .none => {
            const d = st.direction;
            var main: f32 = 0;
            var cross: f32 = 0;
            var count: f32 = 0;
            var ch = c.node(index).first_child;
            while (ch != none) : (ch = c.node(ch).next) {
                const s = measure(c, ch, inner_w);
                if (c.node(ch).style.absolute) continue;
                flexible = flexible or c.node(ch).flexible;
                main += mainOf(d, s);
                cross = @max(cross, crossOf(d, s));
                count += 1;
            }
            main += st.gap * @max(0, count - 1);
            // A row of wrapping text is as tall as its text is at the widths it will get.
            if (d == .row and flexible) cross = fitRow(c, index, inner_w);
            content = sizeOf(d, main, cross);
        },
    }
    const n = c.node(index);
    n.flexible = flexible;
    n.measured_for = avail_w;
    n.content_size = content;
    const w = switch (st.width) {
        .px => |v| v,
        else => content.w + st.padding.horizontal(),
    };
    const h = switch (st.height) {
        .px => |v| v,
        else => content.h + st.padding.vertical(),
    };
    n.measured = .{ .w = clampW(st, w), .h = clampH(st, h) };
    n.basis_w = n.measured.w;
    return n.measured;
}

/// Measures `index` again at the width it gets, if its height depends on width and it was
/// measured at another. Its basis (the width it asked for) stays what it was.
fn remeasure(c: *Context, index: u32, w: f32) void {
    const n = c.node(index);
    if (!n.flexible or @abs(n.measured_for - w) <= epsilon) return;
    const basis = n.basis_w;
    _ = measure(c, index, w);
    c.node(index).basis_w = basis;
}

/// The row's content height once its children have the widths `share` gives them.
fn fitRow(c: *Context, index: u32, inner_w: f32) f32 {
    const kids = share(c, index, inner_w);
    var h: f32 = 0;
    for (kids.ids, kids.mains) |ch, w| {
        remeasure(c, ch, w);
        h = @max(h, c.node(ch).measured.h);
    }
    return h;
}

/// The in-flow children of a box and the main-axis size each gets. Frame memory.
const Kids = struct {
    ids: []u32,
    mains: []f32,
};

/// Base sizes, grown by `grow` into free room or shrunk by `shrink × base` into a shortfall,
/// when the content box is `inner_main` long. As CSS resolves flexible lengths: a child
/// clamped by its min or max is frozen there and the rest is shared again among the others.
fn share(c: *Context, index: u32, inner_main: f32) Kids {
    const st = c.node(index).style;
    const d = st.direction;
    var count: usize = 0;
    var ch = c.node(index).first_child;
    while (ch != none) : (ch = c.node(ch).next) {
        if (!c.node(ch).style.absolute) count += 1;
    }
    const a = c.alloc();
    const kids: Kids = .{
        .ids = a.alloc(u32, count) catch context.oom(),
        .mains = a.alloc(f32, count) catch context.oom(),
    };
    const frozen = a.alloc(bool, count) catch context.oom();
    var base_total: f32 = 0;
    var i: usize = 0;
    ch = c.node(index).first_child;
    while (ch != none) : (ch = c.node(ch).next) {
        if (c.node(ch).style.absolute) continue;
        kids.ids[i] = ch;
        base_total += baseOf(d, c.node(ch));
        i += 1;
    }
    const gaps = st.gap * @as(f32, @floatFromInt(@max(1, count) - 1));
    const growing = inner_main - base_total - gaps > 0;
    for (kids.ids, kids.mains, frozen) |id, *m, *f| {
        const k = c.node(id);
        m.* = baseOf(d, k);
        const factor = if (growing) growOf(d, k.style) else shrinkOf(k);
        f.* = factor == 0;
        if (f.*) m.* = clampMain(d, k.style, m.*);
    }
    const targets = a.alloc(f32, count) catch context.oom();
    // Each round freezes at least one child, so this ends within `count` rounds.
    var round: usize = 0;
    while (round <= count) : (round += 1) {
        var used: f32 = gaps;
        var weight: f32 = 0;
        for (kids.ids, kids.mains, frozen) |id, m, f| {
            const k = c.node(id);
            const base = baseOf(d, k);
            used += if (f) m else base;
            if (!f) weight += if (growing) growOf(d, k.style) else shrinkOf(k) * base;
        }
        if (weight == 0) break;
        const free = inner_main - used;
        var violation: f32 = 0;
        for (kids.ids, kids.mains, frozen, targets) |id, *m, f, *t| {
            if (f) continue;
            const k = c.node(id);
            const base = baseOf(d, k);
            t.* = if (growing)
                base + free * growOf(d, k.style) / weight
            else
                base + free * shrinkOf(k) * base / weight;
            m.* = clampMain(d, k.style, @max(0, t.*));
            violation += m.* - t.*;
        }
        if (@abs(violation) < 1e-4) break;
        // Freeze the children clamped the way the total went: by their min when it is
        // positive, by their max when negative. Then share again among the rest.
        for (kids.mains, frozen, targets) |m, *f, t| {
            if (f.*) continue;
            if ((violation > 0 and m > t + 1e-4) or (violation < 0 and m < t - 1e-4)) f.* = true;
        }
    }
    return kids;
}

fn baseOf(d: Direction, k: *const Node) f32 {
    return switch (mainLen(d, k.style)) {
        .px => |v| v,
        .fill => 0,
        .auto => if (d == .row) k.basis_w else k.measured.h,
    };
}

fn growOf(d: Direction, st: types.Style) f32 {
    if (st.grow > 0) return st.grow;
    return if (mainLen(d, st) == .fill) 1 else 0;
}

fn shrinkOf(k: *const Node) f32 {
    // A scrolling box shows what does not fit by scrolling: it may be shorter than its content.
    return k.style.shrink orelse if (k.flexible or k.style.scroll != .none) 1 else 0;
}

/// Places box `index` at `rect` (window coordinates) and lays out its children.
fn arrange(c: *Context, index: u32, rect: types.Rect) void {
    // Wrapping text gets the lines of the width it has, not the width it was measured at.
    if (c.node(index).first_child == none) remeasure(c, index, rect.w);
    const n = c.node(index);
    n.rect = rect;
    if (n.built_width) |width| if (@abs(width - rect.w) >= epsilon) {
        c.changed = true;
    };
    c.rects.put(c.gpa, n.id, rect) catch context.oom();
    const st = n.style;
    const inner: types.Rect = .{
        .x = rect.x + st.padding.left,
        .y = rect.y + st.padding.top,
        .w = @max(0, rect.w - st.padding.horizontal()),
        .h = @max(0, rect.h - st.padding.vertical()),
    };
    if (n.first_child == none and st.scroll == .none) return;
    const content = scrollContent(c, index, inner);
    arrangeFlow(c, index, content);
    var ch = c.node(index).first_child;
    while (ch != none) : (ch = c.node(ch).next) {
        const k = c.node(ch);
        if (!k.style.absolute) continue;
        const s = k.measured;
        const o = k.style.offset;
        const x = if (k.window_relative) o.x else content.x + o.x;
        const y = if (k.window_relative) o.y else content.y + o.y;
        arrange(c, ch, .{ .x = x, .y = y, .w = s.w, .h = s.h });
    }
}

/// Where a box lays out its children: its content box, or for a scrolling box, a content box
/// as large as the children need on the scrolling axes, moved by the box's offset. The offset
/// is clamped here, so a box whose content shrank never shows empty room past its end.
fn scrollContent(c: *Context, index: u32, inner: types.Rect) types.Rect {
    const n = c.node(index);
    const sc = n.style.scroll;
    if (sc == .none) return inner;
    const full: Size = .{
        .w = if (sc.hasX()) @max(inner.w, n.content_size.w) else inner.w,
        .h = if (sc.hasY()) @max(inner.h, n.content_size.h) else inner.h,
    };
    const max: types.Point = .{ .x = full.w - inner.w, .y = full.h - inner.h };
    n.scroll_max = max;
    const s = c.useState(context.ScrollState, n.id);
    const old_offset = s.offset;
    const old_max = s.max;
    s.max = max;
    s.offset = .{
        .x = std.math.clamp(s.offset.x, 0, max.x),
        .y = if (n.style.reveal_scroll_end_y or (n.style.follow_scroll_end_y and old_max.y - old_offset.y < 0.5))
            max.y
        else
            std.math.clamp(old_offset.y, 0, max.y),
    };
    if (s.has_bar and (old_max.y != max.y or old_offset.y != s.offset.y)) c.changed = true;
    if (s.has_horizontal_bar and (old_max.x != max.x or old_offset.x != s.offset.x)) c.changed = true;
    return .{ .x = inner.x - s.offset.x, .y = inner.y - s.offset.y, .w = full.w, .h = full.h };
}

fn arrangeFlow(c: *Context, index: u32, inner: types.Rect) void {
    const st = c.node(index).style;
    const d = st.direction;
    const inner_size: Size = .{ .w = inner.w, .h = inner.h };
    const inner_main = mainOf(d, inner_size);
    const inner_cross = crossOf(d, inner_size);

    // A column's children get their widths first: wrapping text then knows its height.
    if (d == .column) {
        var ch = c.node(index).first_child;
        while (ch != none) : (ch = c.node(ch).next) {
            if (c.node(ch).style.absolute) continue;
            remeasure(c, ch, crossSize(d, st.align_items, c.node(ch), inner_cross));
        }
    }
    const kids = share(c, index, inner_main);
    if (d == .row) for (kids.ids, kids.mains) |ch, m| remeasure(c, ch, m);

    var total: f32 = 0;
    for (kids.mains) |m| total += m;
    const count: f32 = @floatFromInt(kids.ids.len);
    total += st.gap * @max(0, count - 1);
    const left = inner_main - total;
    var pos: f32 = switch (st.justify) {
        .start, .space_between => 0,
        .center => @max(0, left) / 2,
        .end => @max(0, left),
    };
    var gap = st.gap;
    if (st.justify == .space_between and count > 1 and left > 0) gap += left / (count - 1);

    for (kids.ids, kids.mains) |ch, m| {
        const x = crossSize(d, st.align_items, c.node(ch), inner_cross);
        const room = inner_cross - x;
        const off: f32 = switch (st.align_items) {
            .start, .stretch => 0,
            .center => room / 2,
            .end => room,
        };
        const s = sizeOf(d, m, x);
        const origin: types.Point = if (d == .row)
            .{ .x = inner.x + pos, .y = inner.y + off }
        else
            .{ .x = inner.x + off, .y = inner.y + pos };
        arrange(c, ch, .{ .x = origin.x, .y = origin.y, .w = s.w, .h = s.h });
        pos += m + gap;
    }
}

fn crossSize(d: Direction, a: types.Align, k: *const Node, inner_cross: f32) f32 {
    const st = k.style;
    const v = switch (crossLen(d, st)) {
        .px => |v| v,
        .fill => inner_cross,
        .auto => if (a == .stretch) inner_cross else crossOf(d, k.measured),
    };
    return clampCross(d, st, v);
}
