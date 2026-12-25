//! UI-thread-only projection. Layout-only boxes are transparent; named controls own their
//! decorative children. No copy of the frame tree or its strings survives a callback.
const std = @import("std");
const w = @import("../system/win32.zig");
const context = @import("../../../frame/context.zig");
const types = @import("../../../core/types.zig");
const api = @import("uia_api.zig");
const none = context.none;
const Context = context.Context;
const Node = context.Node;
const Hr = api.Hr;
const allocator = std.heap.smp_allocator;

pub fn find(c: *const Context, id: types.Id) ?u32 {
    if (c.nodes.items.len == 0) return null;
    if (id == context.root_id) return 0;
    const index = c.seen.get(id) orelse return null;
    if (!exposed(c, index)) return null;
    return index;
}

fn exposed(c: *const Context, index: u32) bool {
    const n = c.nodes.items[index];
    if (n.semantic == .none or c.seen.get(n.id) != index) return false;
    if (c.modal_scope != none and rect(c, index).isEmpty()) return false;
    var in_scope = c.modal_scope == none;
    var p = n.parent;
    while (p != 0) : (p = c.nodes.items[p].parent) {
        if (p == c.modal_scope) in_scope = true;
        if (ownsChildren(c.nodes.items[p])) return false;
    }
    return in_scope;
}

fn ownsChildren(n: Node) bool {
    return switch (n.semantic) {
        .button, .checkbox, .toggle, .textbox => true,
        else => false,
    };
}

fn parent(c: *const Context, index: u32) u32 {
    if (index == 0) return none;
    var p = c.nodes.items[index].parent;
    while (p != 0 and !exposed(c, p)) : (p = c.nodes.items[p].parent) {}
    return p;
}

// Node indices are in preorder. Walk through transparent wrapper boxes, not into
// other fragments, and stop at the end of this parent's subtree.
pub fn navigate(c: *const Context, index: u32, direction: i32) u32 {
    if (direction == 0) return parent(c, index);
    const child = direction == 3 or direction == 4;
    const p = if (child) index else parent(c, index);
    if (p == none or ownsChildren(c.nodes.items[p])) return none;
    var previous: u32 = none;
    var at = c.nodes.items[p].first_child;
    while (at != none) {
        const n = c.nodes.items[at];
        if (exposed(c, at)) {
            if (direction == 3 or (direction == 1 and previous == index)) return at;
            if (direction == 2 and at == index) return previous;
            previous = at;
        } else if (n.first_child != none and !ownsChildren(n)) {
            at = n.first_child;
            continue;
        }
        while (at != p and c.nodes.items[at].next == none) at = c.nodes.items[at].parent;
        at = if (at == p) none else c.nodes.items[at].next;
    }
    return if (direction == 4) previous else none;
}

pub fn label(c: *const Context, index: u32) ?[]const u8 {
    const n = c.nodes.items[index];
    if (n.name) |name| return name;
    if (n.semantic == .list_item) {
        var i = navigate(c, index, 3);
        while (i != none) : (i = navigate(c, i, 1)) {
            const item = c.nodes.items[i];
            if (item.semantic == .text) if (item.name) |name| return name;
        }
    }
    return null;
}

pub fn pattern(n: Node) ?api.Part {
    return switch (n.semantic) {
        .button => .invoke,
        .checkbox, .toggle => .toggle,
        .textbox => |t| if (t.value != null) .value else null,
        else => null,
    };
}

pub fn disabled(n: Node) bool {
    return n.semantic == .button and n.semantic.button.disabled;
}

pub fn rect(c: *const Context, index: u32) types.Rect {
    const root: types.Rect = .{ .w = c.size.w, .h = c.size.h };
    var r = c.nodes.items[index].rect.intersect(root);
    var at = index;
    while (at != 0 and c.nodes.items[at].style.layer != .overlay) {
        at = c.nodes.items[at].parent;
        const p = c.nodes.items[at];
        if (p.style.clip or p.style.scroll != .none) r = r.intersect(p.rect);
    }
    return r;
}

pub fn fromPoint(c: *const Context, p: types.Point) u32 {
    if (c.nodes.items.len == 0 or !rect(c, 0).contains(p)) return none;
    var best: u32 = 0;
    var best_layer: u32 = 0;
    var i: u32 = 1;
    while (i < c.nodes.items.len) : (i += 1) {
        if (!exposed(c, i) or !rect(c, i).contains(p)) continue;
        var at = i;
        while (at != 0 and c.nodes.items[at].style.layer != .overlay) at = c.nodes.items[at].parent;
        if (at >= best_layer) {
            best = i;
            best_layer = at;
        }
    }
    return best;
}

pub fn controlType(n: Node) i32 {
    return switch (n.semantic) {
        .none => 50032, // Window (the fragment root)
        .text => 50020,
        .button => 50000,
        .checkbox, .toggle => 50002,
        .textbox => 50004,
        .slider => 50015,
        .progress => 50012,
        .group => 50026,
        .list => 50008,
        .list_item => 50007,
        .image => 50006,
        .separator => 50038,
    };
}

pub fn string(s: []const u8, out: *api.Bstr) Hr {
    const wide = std.unicode.utf8ToUtf16LeAlloc(allocator, s) catch |err| return switch (err) {
        error.OutOfMemory => api.out_of_memory,
        error.InvalidUtf8 => api.invalid_arg,
    };
    defer allocator.free(wide);
    out.* = api.SysAllocStringLen(wide.ptr, std.math.cast(u32, wide.len) orelse return api.out_of_memory);
    return if (out.* != null) api.ok else api.out_of_memory;
}

pub fn property(c: *Context, hwnd: w.HWND, i: u32, id: i32, out: *api.Variant) Hr {
    const n = c.node(i).*;
    const available_pattern = pattern(n);
    switch (id) {
        30003 => out.* = .{ .vt = 3, .data = .{ .integer = controlType(n) } }, // ControlType
        30008 => boolean(out, w.GetFocus() == hwnd and (c.focus == n.id or (i == 0 and find(c, c.focus) == null))),
        30009 => boolean(out, i == 0 or n.focusable),
        30010 => boolean(out, !disabled(n)),
        30016, 30017 => boolean(out, true),
        30019 => boolean(out, n.semantic == .textbox and n.semantic.textbox.value == null),
        30022 => boolean(out, w.IsWindowVisible(hwnd) == 0 or rect(c, i).isEmpty()), // IsOffscreen
        30031 => boolean(out, available_pattern == .invoke),
        30041 => boolean(out, available_pattern == .toggle),
        30043 => boolean(out, available_pattern == .value),
        30046 => if (available_pattern == .value) boolean(out, n.semantic.textbox.read_only), // Value.IsReadOnly
        30079 => if (n.semantic == .button) if (n.semantic.button.selected) |selected| boolean(out, selected),
        30086 => if (available_pattern == .toggle) { // Toggle.ToggleState
            const state = if (n.semantic == .checkbox) n.semantic.checkbox else n.semantic.toggle;
            out.* = .{ .vt = 3, .data = .{ .integer = @intFromBool(state) } };
        },
        30005, 30011, 30024, 30045 => {
            var buf: [16]u8 = undefined;
            const s = switch (id) {
                30005 => label(c, i) orelse return api.ok, // HWND host supplies the title.
                30011 => if (i == 0) return api.ok else std.fmt.bufPrint(&buf, "{x:0>16}", .{n.id}) catch unreachable,
                30024 => "zigui",
                30045 => if (available_pattern == .value) n.semantic.textbox.value.? else return api.ok,
                else => unreachable,
            };
            var text: api.Bstr = null;
            const hr = string(s, &text);
            if (hr >= 0) out.* = .{ .vt = 8, .data = .{ .string = text } };
            return hr;
        },
        else => {},
    }
    return api.ok;
}

fn boolean(out: *api.Variant, value: bool) void {
    out.* = .{ .vt = 11, .data = .{ .boolean = if (value) -1 else 0 } };
}
