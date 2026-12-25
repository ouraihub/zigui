//! One frame: answer the input from the last layout, build, lay out, paint, and build again
//! (at most `max_builds` times) while an interaction changed the app's state, so the screen
//! never lags the state.
//!
//! Interaction rules:
//! - The hot box is the topmost interactive box under the pointer in the last layout; it and
//!   its interactive ancestors are hovered (as CSS `:hover`).
//! - A press makes the hot box active (and focused, if focusable). A release over the same
//!   box clicks it. Enter or Space clicks the focused box; Tab and Shift+Tab move focus in
//!   tree order.
//! - The wheel scrolls the innermost scrolling box under the pointer that can still move that
//!   way; one at its edge passes the wheel to the box around it.
//! - Events belong to the frame's first build: a rebuild sees no press, release or key.
const std = @import("std");
const types = @import("../core/types.zig");
const context = @import("context.zig");
const layout = @import("layout.zig");
const paint = @import("paint.zig");
const input_mod = @import("../core/input.zig");
const Context = context.Context;
const none = context.none;

pub const max_builds = 3;

pub const InteractOptions = struct {
    focusable: bool = true,
    /// Pointer activation does not change keyboard focus (e.g. completion rows).
    preserve_focus: bool = false,
    /// Accessible name; Tester finds the box by it.
    name: ?[]const u8 = null,
    cursor: @import("../core/intent.zig").Cursor = .hand,
};

pub fn runFrame(c: *Context, view: context.View) void {
    c.frame_no += 1;
    c.action = null;
    c.text.setRenderingMode(c.theme.text_rendering);
    answerInput(c);
    var builds: u32 = 0;
    while (true) {
        build(c, view);
        updateHot(c);
        builds += 1;
        c.input.clearEvents();
        c.clicked = 0;
        c.completion_target = 0;
        c.tab_target = 0;
        c.released_active = 0;
        if (!c.changed) break;
        if (builds == max_builds) {
            c.log.debug("ui.frame.rebuild_limit", .{ .builds = builds });
            break;
        }
    }
    c.cursor = if (c.hot_index == none) .arrow else c.hits.items[c.hot_index].cursor;
    c.state.sweep(c.gpa, c.alloc(), c.frame_no) catch context.oom();
}

fn build(c: *Context, view: context.View) void {
    _ = c.arena_state.reset(.retain_capacity);
    c.nodes.clearRetainingCapacity();
    c.stack.clearRetainingCapacity();
    c.seen.clearRetainingCapacity();
    c.next_key = null;
    c.duplicates = 0;
    c.changed = false;
    c.first_duplicate = null;
    c.animating = false;
    c.frame_after_ms = null;
    c.ime_caret = null;
    c.keyboard_owner = 0;
    c.tab_owner = 0;
    c.meta_owner = 0;
    c.completion_owner = 0;
    c.completion_anchor = null;
    c.regions.clearRetainingCapacity();
    c.region_nodes.clearRetainingCapacity();
    c.nodes.append(c.gpa, .{
        .id = context.root_id,
        .label = .{ .seq = 0 },
        .style = .{ .width = .{ .px = c.size.w }, .height = .{ .px = c.size.h } },
    }) catch context.oom();
    c.stack.append(c.gpa, 0) catch context.oom();
    view.run(view.ptr, c);
    std.debug.assert(c.stack.items.len == 1); // a box was opened and not ended
    layout.run(c);
    if (c.completion_anchor) |anchor| {
        if (c.rectOf(anchor.id)) |rect| {
            if (!std.meta.eql(rect, anchor.rect)) c.changed = true;
        }
    }
    for (c.regions.items, c.region_nodes.items) |*r, n| r.rect = c.node(n).rect;
    if (c.ime_caret) |*caret| {
        const box = c.node(caret.node).rect;
        caret.rect.x += box.x;
        caret.rect.y += box.y;
    }
    paint.run(c);
}

fn answerInput(c: *Context) void {
    const in = &c.input;
    updateHot(c);
    if (in.pressed) {
        c.active = c.hot;
        if (c.hot_index == none) {
            c.focus = 0;
        } else {
            const hit = c.hits.items[c.hot_index];
            if (!hit.preserve_focus) c.focus = if (hit.focusable) c.hot else 0;
        }
    }
    if (in.released) {
        c.released_active = c.active;
        if (c.active != 0 and c.active == c.hot) c.clicked = c.active;
        c.active = 0;
    }
    if (!in.pointer_down and !in.released) c.active = 0;
    if (in.wheel.x != 0 or in.wheel.y != 0) wheel(c, in.pointer, in.wheel);
    if (c.focus != 0 and c.focus == c.completion_owner and
        std.mem.indexOfScalar(types.Id, c.focus_order.items, c.focus) != null)
        c.completion_target = c.focus;
    c.keyboard_target = if (c.focus == c.keyboard_owner and
        std.mem.indexOfScalar(types.Id, c.focus_order.items, c.focus) != null) c.focus else 0;
    c.tab_target = if (c.focus == c.tab_owner) c.focus else 0;
    for (in.keys()) |e| switch (e.key) {
        .tab => if (in.preedit == null and in.ime_commit == null and !e.mods.alt and !e.mods.super and
            (if (c.keyboard_target != 0 or (c.focus != 0 and c.focus == c.tab_target)) e.mods.ctrl else !e.mods.ctrl and
                !(c.focus == c.completion_target and c.completion_target != 0 and
                    e.mods == input_mod.Mods{}))) moveFocus(c, e.mods.shift),
        .enter, .space => if (e.mods == input_mod.Mods{} and c.focus != 0 and
            in.preedit == null and in.ime_commit == null and
            c.keyboard_target == 0 and
            !(e.key == .enter and c.focus == c.completion_target))
        {
            c.clicked = c.focus;
        },
        else => {},
    };
}

fn updateHot(c: *Context) void {
    c.hot_index = hotAt(c, c.input.pointer);
    c.hot = if (c.hot_index == none) 0 else c.hits.items[c.hot_index].id;
}

fn hotAt(c: *const Context, p: types.Point) u32 {
    var i = c.hits.items.len;
    while (i > 0) {
        i -= 1;
        if (c.hits.items[i].rect.contains(p)) return @intCast(i);
    }
    return none;
}

fn wheel(c: *Context, p: types.Point, d: types.Point) void {
    var i = c.scrollers.items.len;
    while (i > c.wheel_scope_start) {
        i -= 1;
        const sc = c.scrollers.items[i];
        if (!sc.rect.contains(p)) continue;
        const s = c.state.get(context.ScrollState, sc.id) orelse continue;
        const next: types.Point = .{
            .x = std.math.clamp(s.offset.x + d.x, 0, sc.max.x),
            .y = std.math.clamp(s.offset.y + d.y, 0, sc.max.y),
        };
        if (next.x == s.offset.x and next.y == s.offset.y) continue;
        s.offset = next;
        return;
    }
}

fn moveFocus(c: *Context, backward: bool) void {
    const order = c.focus_order.items;
    if (order.len == 0) return;
    const at = std.mem.indexOfScalar(types.Id, order, c.focus);
    const next = if (at) |i|
        (if (backward) (i + order.len - 1) % order.len else (i + 1) % order.len)
    else if (backward) order.len - 1 else 0;
    c.focus = order[next];
}

/// Makes box `index` interactive and says how the pointer and keyboard treated it.
pub fn interact(c: *Context, index: u32, opts: InteractOptions) input_mod.Interaction {
    const n = c.node(index);
    n.interactive = true;
    n.focusable = opts.focusable;
    n.preserve_focus = opts.preserve_focus;
    n.cursor = opts.cursor;
    if (opts.name) |name| n.name = name;
    const id = n.id;
    const clicked = c.clicked == id;
    // A click usually changes the app's state: build again before drawing.
    if (clicked) c.changed = true;
    return .{
        .id = id,
        .hovered = isHovered(c, id),
        .pressed = c.active == id and c.hot == id,
        .clicked = clicked,
        .focused = c.focus == id,
    };
}

fn isHovered(c: *const Context, id: types.Id) bool {
    var i = c.hot_index;
    while (i != none) : (i = c.hits.items[i].parent) {
        if (c.hits.items[i].id == id) return true;
    }
    return false;
}
