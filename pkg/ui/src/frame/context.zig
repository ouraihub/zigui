//! The context a view builds its frame with: the tree of boxes, their ids, the input, and
//! widget state kept by id. Views are immediate mode: a function of the app's state, run
//! again on every event. See loop.zig for the build loop and interaction rules.
//!
//! Builders do not return allocation errors: a view is a plain `fn (*State, *Context) void`,
//! and running out of memory while building a frame panics with a clear message, as running
//! out of stack would.
const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("../core/types.zig");
const text_mod = @import("../text/system.zig");
const Theme = @import("../core/theme.zig").Theme;
const Input = @import("../core/input.zig").Input;
const StateStore = @import("state.zig").StateStore;
const Instance = @import("../render/instance.zig").Instance;
const Canvas = @import("canvas.zig").Canvas;
const frame = @import("loop.zig");
const base = @import("zigui_base");
const intent = @import("../core/intent.zig");

const Id = types.Id;
pub const none = std.math.maxInt(u32);
pub const root_id: Id = 0x7a69_6775_695f_726f; // "ziguiro"

pub const TextContent = struct {
    str: []const u8,
    style: text_mod.TextStyle,
    color: types.Color,
    /// Set by layout.
    lines: []const text_mod.Line = &.{},
};

pub const Content = union(enum) {
    none,
    text: TextContent,
    canvas: *Canvas,
    image: @import("../render/image.zig").Image,
};

/// How a box's id was made from its parent's: its place among unkeyed siblings, or a key.
pub const Label = union(enum) {
    seq: u32,
    str: []const u8,
    int: u64,
};

pub const Node = struct {
    id: Id,
    label: Label,
    parent: u32 = none,
    first_child: u32 = none,
    last_child: u32 = none,
    next: u32 = none,
    /// Unkeyed children opened so far, for the next one's id.
    child_seq: u32 = 0,
    style: types.Style = .{},
    content: Content = .none,
    /// Accessible name, and the text Tester finds the box by.
    name: ?[]const u8 = null,
    interactive: bool = false,
    focusable: bool = false,
    preserve_focus: bool = false,
    semantic: @import("../core/semantics.zig").Semantic = .none,
    /// The pointer's shape over this box when it is the hot one.
    cursor: intent.Cursor = .arrow,
    window_relative: bool = false,
    focus_scope: bool = false,
    modal_scope: bool = false,
    /// Width assumed by a build-time renderer; arrange requests a rebuild if it differs.
    built_width: ?f32 = null,
    /// Set by layout: wrapping text, or a box holding some, whose height depends on width.
    flexible: bool = false,
    measured: types.Size = .{},
    /// The width `measured` was made for: wrapping text needs measuring again at another.
    measured_for: f32 = -1,
    /// The width first measured in this build, at the room the parent offered: a row shares
    /// its room from these, so measuring again at a narrower width doesn't change the share.
    basis_w: f32 = 0,
    /// Set by measure: the content's size, before padding, fixed sizes and clamps.
    content_size: types.Size = .{},
    /// Set by arrange for a scrolling box: how far its offset may go on each axis.
    scroll_max: types.Point = .{},
    /// Window coordinates, logical points.
    rect: types.Rect = .{},
};

/// A scrolling box's offset, kept by its id.
pub const ScrollState = struct {
    offset: types.Point = .{},
    max: types.Point = .{},
    has_bar: bool = false,
    thumb: Id = 0,
    drag_from: f32 = 0,
    horizontal_thumb: Id = 0,
    horizontal_grab: f32 = 0,
    has_horizontal_bar: bool = false,
};

/// A scrolling box as the last paint left it: where the wheel reaches it, and how far it
/// can move. Paint order, so later ones are nested inside or drawn over earlier ones.
pub const Scroller = struct {
    id: Id,
    rect: types.Rect,
    max: types.Point,
};

/// An interactive box as the last layout left it: where it can be hit (clipped), in paint
/// order, and the nearest interactive box enclosing it.
pub const Hit = struct {
    id: Id,
    rect: types.Rect,
    parent: u32,
    focusable: bool,
    preserve_focus: bool = false,
    cursor: intent.Cursor,
};

pub const AccessibleEdit = struct {
    id: Id,
    text: []const u8,
    result: ?@import("../text/edit_buffer.zig").Error!void = null,
};

/// A view and the state it draws, type-erased so the frame loop is not generic.
pub const View = struct {
    ptr: *anyopaque,
    run: *const fn (*anyopaque, *Context) void,

    pub fn init(state: anytype, comptime f: fn (@TypeOf(state), *Context) void) View {
        const S = @TypeOf(state);
        return .{ .ptr = @ptrCast(@constCast(state)), .run = struct {
            fn run(p: *anyopaque, c: *Context) void {
                f(@as(S, @ptrCast(@alignCast(p))), c);
            }
        }.run };
    }
};

pub const Context = struct {
    gpa: Allocator,
    arena_state: std.heap.ArenaAllocator,
    text: text_mod.TextSystem,
    theme: Theme = .light,
    /// Physical pixels per logical point.
    scale: f32 = 1,
    /// The window's size, logical points.
    size: types.Size,
    input: Input = .{},
    /// Host-provided monotonic milliseconds and native keyboard activation.
    time_ms: u64 = 0,
    window_active: bool = true,

    nodes: std.ArrayList(Node) = .empty,
    stack: std.ArrayList(u32) = .empty,
    seen: std.AutoHashMapUnmanaged(Id, u32) = .empty,
    next_key: ?Label = null,
    /// Ids that two boxes shared in the last build: a missing or repeated key.
    duplicates: u32 = 0,
    /// The node indices of the first clash in the last build, for `pathOf` in diagnostics.
    first_duplicate: ?[2]u32 = null,
    /// Injected by the host; libraries never log to a global.
    log: base.Logger = .disabled,

    /// From the last layout: every box's rectangle, and the interactive boxes.
    rects: std.AutoHashMapUnmanaged(Id, types.Rect) = .empty,
    hits: std.ArrayList(Hit) = .empty,
    focus_order: std.ArrayList(Id) = .empty,
    scrollers: std.ArrayList(Scroller) = .empty,
    wheel_scope_start: usize = 0,
    /// Backdrop of the topmost visible modal from the last paint, or `none`.
    modal_scope: u32 = none,
    /// The node of each entry in `regions`, for layout to fill in its rectangle.
    region_nodes: std.ArrayList(u32) = .empty,
    hot_index: u32 = none,

    state: StateStore = .{},
    hot: Id = 0,
    active: Id = 0,
    released_active: Id = 0,
    focus: Id = 0,
    /// A surface that owns Tab, Enter and Space instead of keyboard navigation/activation.
    keyboard_owner: Id = 0,
    keyboard_target: Id = 0,
    /// A text field that consumes plain Tab without taking over other shortcuts.
    tab_owner: Id = 0,
    tab_target: Id = 0,
    /// Focused surface opting into native Alt-modified printable text as Meta.
    meta_owner: Id = 0,
    /// Completion owner published by the last build, and the recipient in this input frame.
    completion_owner: Id = 0,
    completion_target: Id = 0,
    completion_anchor: ?struct { id: Id, rect: types.Rect } = null,
    /// The box clicked (or activated from the keyboard) in this frame's first build.
    clicked: Id = 0,
    /// An interaction changed the app's state during this build: build again before drawing.
    changed: bool = false,
    frame_no: u64 = 0,
    instances: std.ArrayList(Instance) = .empty,
    images: std.ArrayList(@import("../render/image.zig").Image) = .empty,

    /// Requests to the window, made while building; read after the frame.
    /// The pointer's shape: the hot box's cursor, answered from the last layout.
    cursor: intent.Cursor = .arrow,
    /// Focused editor that requested a hidden pointer; native pointer input clears it.
    pointer_hidden_owner: Id = 0,
    /// Rectangles of a frameless window's title bar, from this frame's layout.
    regions: std.ArrayList(intent.RegionRect) = .empty,
    /// A window action asked for in this frame (a title bar button), done after it.
    action: ?intent.Action = null,
    /// Something is moving: run another frame at the next vblank.
    animating: bool = false,
    /// Request a one-shot frame after this delay, in milliseconds.
    frame_after_ms: ?u32 = null,
    /// The system clipboard (or a memory one under Tester); null where there is none.
    clipboard: ?intent.Clipboard = null,
    /// Internal: the focused field's caret, relative to its node until layout completes.
    ime_caret: ?struct { owner: Id, node: u32, rect: types.Rect } = null,
    /// One-shot replacement from an accessibility client, consumed only by its target field.
    accessible_edit: ?*AccessibleEdit = null,

    pub fn init(gpa: Allocator, text: text_mod.TextSystem, size: types.Size) Context {
        return .{ .gpa = gpa, .arena_state = .init(gpa), .text = text, .size = size };
    }

    pub fn deinit(c: *Context) void {
        c.state.deinit(c.gpa);
        c.nodes.deinit(c.gpa);
        c.stack.deinit(c.gpa);
        c.seen.deinit(c.gpa);
        c.rects.deinit(c.gpa);
        c.hits.deinit(c.gpa);
        c.focus_order.deinit(c.gpa);
        c.scrollers.deinit(c.gpa);
        c.regions.deinit(c.gpa);
        c.region_nodes.deinit(c.gpa);
        c.instances.deinit(c.gpa);
        c.images.deinit(c.gpa);
        c.arena_state.deinit();
        c.* = undefined;
    }

    pub const runFrame = frame.runFrame;
    pub const interact = frame.interact;

    /// Frame memory: valid until the next frame starts. Never keep it or hand it to a thread.
    pub fn alloc(c: *Context) Allocator {
        return c.arena_state.allocator();
    }

    pub fn node(c: *Context, index: u32) *Node {
        return &c.nodes.items[index];
    }

    /// The box being built: the innermost open one.
    pub fn current(c: *Context) u32 {
        return c.stack.items[c.stack.items.len - 1];
    }

    /// Gives the next box an id from `k` instead of its place: for boxes that come and go or
    /// move (list rows, tabs, messages). `k` must outlive the frame or be a literal.
    pub fn key(c: *Context, k: []const u8) void {
        c.next_key = .{ .str = k };
    }

    pub fn keyInt(c: *Context, k: u64) void {
        c.next_key = .{ .int = k };
    }

    /// Opens a box as the current one's last child; close it with `end`.
    pub fn open(c: *Context, style: types.Style) u32 {
        const i = c.add(style, .none);
        c.stack.append(c.gpa, i) catch oom();
        return i;
    }

    pub fn end(c: *Context) void {
        std.debug.assert(c.stack.items.len > 1); // `end` without `open`
        _ = c.stack.pop();
    }

    /// A box with content and no children.
    pub fn leaf(c: *Context, style: types.Style, content: Content) u32 {
        return c.add(style, content);
    }

    /// The box's rectangle in the last layout, if it was in that tree.
    pub fn rectOf(c: *const Context, id: Id) ?types.Rect {
        return c.rects.get(id);
    }

    /// Whether this stable ID has been emitted in the current build.
    pub fn hasNode(c: *const Context, id: Id) bool {
        return c.seen.contains(id);
    }

    /// Whether the focused control is the given node or a child in the current build.
    pub fn focusWithin(c: *const Context, root: Id) bool {
        const index = c.seen.get(root) orelse return false;
        var at = c.seen.get(c.focus) orelse return false;
        while (at != none) : (at = c.nodes.items[at].parent) {
            if (at == index) return true;
        }
        return false;
    }

    /// Finds a built focus target: textbox, selected button, other button, then group.
    /// Call after emitting the subtree. Does not depend on previous layout geometry.
    pub fn preferredFocusWithin(c: *const Context, root: Id) ?Id {
        const start = c.seen.get(root) orelse return null;
        var at = start;
        var group: ?Id = null;
        var button: ?Id = null;
        var selected: ?Id = null;
        while (true) {
            const n = c.nodes.items[at];
            if (n.focusable) switch (n.semantic) {
                .textbox => return n.id,
                .button => |state| {
                    if (button == null) button = n.id;
                    if (selected == null and (state.selected orelse false)) selected = n.id;
                },
                .group => if (group == null) {
                    group = n.id;
                },
                else => {},
            };
            if (n.first_child != none) {
                at = n.first_child;
                continue;
            }
            while (at != start and c.nodes.items[at].next == none) at = c.nodes.items[at].parent;
            if (at == start) break;
            at = c.nodes.items[at].next;
        }
        return selected orelse button orelse group;
    }

    /// Moves keyboard focus and requests a rebuild for focus rings and caret placement.
    /// The caller supplies a built focus target, or zero to clear focus.
    pub fn setFocus(c: *Context, id: Id) void {
        if (c.focus == id) return;
        c.focus = id;
        c.changed = true;
    }

    /// The scroll offset of the scrolling box `id`, as the last layout clamped it.
    pub fn scrollOffset(c: *Context, id: Id) types.Point {
        const s = c.state.get(ScrollState, id) orelse return .{};
        return s.offset;
    }

    /// Scrolls a laid-out child into view along its container's scrolling axes.
    pub fn revealScrollChild(c: *Context, parent: Id, child: Id) bool {
        const view = c.rectOf(parent) orelse return false;
        const target = c.rectOf(child) orelse return false;
        const s = c.state.get(ScrollState, parent) orelse return false;
        const next: types.Point = .{
            .x = revealAxis(s.offset.x, s.max.x, view.x, view.w, target.x, target.w),
            .y = revealAxis(s.offset.y, s.max.y, view.y, view.h, target.y, target.h),
        };
        if (next.x != s.offset.x or next.y != s.offset.y) {
            s.offset = next;
            c.changed = true;
        }
        return true;
    }

    fn revealAxis(offset: f32, max: f32, view: f32, span: f32, start: f32, size: f32) f32 {
        const delta = if (start < view or size > span) start - view else @max(0, start + size - view - span);
        return std.math.clamp(offset + delta, 0, max);
    }

    /// Distance from the end of a vertical viewport, including input this frame.
    pub fn scrollRemainingY(c: *const Context, id: Id) f32 {
        const s = c.state.get(ScrollState, id) orelse return 0;
        return @max(0, s.max.y - s.offset.y);
    }

    /// Widget state of type `T` kept for box `id` while the box keeps appearing.
    pub fn useState(c: *Context, comptime T: type, id: Id) *T {
        return c.state.use(c.gpa, T, id, c.frame_no) catch oom();
    }

    /// Makes box `index` part of a frameless window's title bar; its rectangle is taken
    /// after layout. Interactive boxes over it (buttons) stay clickable.
    pub fn titleRegion(c: *Context, index: u32, kind: intent.Region) void {
        c.regions.append(c.gpa, .{ .rect = .{}, .kind = kind }) catch oom();
        c.region_nodes.append(c.gpa, index) catch oom();
    }

    /// Asks the window to minimize, maximize or close after this frame.
    pub fn request(c: *Context, a: intent.Action) void {
        c.action = a;
    }

    /// Asks for another frame at the next vblank, for animations.
    pub fn animate(c: *Context) void {
        c.animating = true;
    }

    /// Declares a caret rectangle relative to the focused field's box, in logical points.
    pub fn reportCaret(c: *Context, index: u32, rect: types.Rect) void {
        const owner = c.node(index).id;
        if (owner == c.focus) c.ime_caret = .{ .owner = owner, .node = index, .rect = rect };
    }

    /// Returns the current marked text only to the field that owns the composition.
    pub fn preedit(c: *const Context, owner: Id) ?@import("../core/input.zig").Preedit {
        const marked = c.input.preedit orelse return null;
        return if (marked.owner == owner and c.focus == owner) marked else null;
    }

    fn add(c: *Context, style: types.Style, content: Content) u32 {
        const parent = c.current();
        const label = c.next_key orelse l: {
            const seq = c.node(parent).child_seq;
            c.node(parent).child_seq += 1;
            break :l Label{ .seq = seq };
        };
        c.next_key = null;
        const id = childId(c.node(parent).id, label);
        const index: u32 = @intCast(c.nodes.items.len);
        c.nodes.append(c.gpa, .{
            .id = id,
            .label = label,
            .parent = parent,
            .style = style,
            .content = content,
        }) catch oom();
        const p = c.node(parent);
        if (p.last_child == none) p.first_child = index else c.node(p.last_child).next = index;
        p.last_child = index;
        c.noteId(id, index);
        return index;
    }

    fn noteId(c: *Context, id: Id, index: u32) void {
        const gop = c.seen.getOrPut(c.gpa, id) catch oom();
        if (!gop.found_existing) {
            gop.value_ptr.* = index;
            return;
        }
        c.duplicates += 1;
        if (c.first_duplicate == null) c.first_duplicate = .{ gop.value_ptr.*, index };
        // Keys may be user data (file names, titles): log the fact and depth, never the path.
        c.log.warn("ui.context.duplicate_id", .{ .depth = c.stack.items.len });
    }

    /// Where box `index` is in the tree, as `/0/k:row-3/1`, for diagnostics.
    pub fn pathOf(c: *Context, index: u32, buf: []u8) []const u8 {
        var parts: [32]u32 = undefined;
        var n: usize = 0;
        var i = index;
        while (i != 0 and i != none and n < parts.len) : (i = c.node(i).parent) {
            parts[n] = i;
            n += 1;
        }
        var w: std.Io.Writer = .fixed(buf);
        while (n > 0) {
            n -= 1;
            switch (c.node(parts[n]).label) {
                .seq => |s| w.print("/{d}", .{s}) catch break,
                .str => |s| w.print("/k:{s}", .{s}) catch break,
                .int => |v| w.print("/#{d}", .{v}) catch break,
            }
        }
        return w.buffered();
    }
};

pub fn childId(parent: Id, label: Label) Id {
    var h = std.hash.Wyhash.init(parent);
    switch (label) {
        .seq => |s| {
            h.update(&.{0});
            h.update(std.mem.asBytes(&s));
        },
        .str => |s| {
            h.update(&.{1});
            h.update(s);
        },
        .int => |v| {
            h.update(&.{2});
            h.update(std.mem.asBytes(&v));
        },
    }
    return h.final();
}

pub fn oom() noreturn {
    @panic("zigui: out of memory while building a frame");
}
