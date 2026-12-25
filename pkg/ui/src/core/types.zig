//! Geometry, color and box style shared by every ui layer. Lengths are logical points; the
//! painter multiplies by the window scale to reach physical pixels.
const std = @import("std");

pub const Id = u64;

/// sRGB-encoded, straight (not premultiplied) alpha.
pub const Color = struct {
    r: f32 = 0,
    g: f32 = 0,
    b: f32 = 0,
    a: f32 = 1,

    pub const transparent: Color = .{ .a = 0 };
    pub const black: Color = .{};
    pub const white: Color = .{ .r = 1, .g = 1, .b = 1 };

    /// `0xRRGGBB`, opaque.
    pub fn hex(v: u24) Color {
        return .{
            .r = @as(f32, @floatFromInt((v >> 16) & 0xff)) / 255,
            .g = @as(f32, @floatFromInt((v >> 8) & 0xff)) / 255,
            .b = @as(f32, @floatFromInt(v & 0xff)) / 255,
        };
    }

    pub fn withAlpha(c: Color, a: f32) Color {
        return .{ .r = c.r, .g = c.g, .b = c.b, .a = a };
    }

    /// Premultiplied, as the renderers blend.
    pub fn premul(c: Color) [4]f32 {
        return .{ c.r * c.a, c.g * c.a, c.b * c.a, c.a };
    }
};

pub const Point = struct {
    x: f32 = 0,
    y: f32 = 0,
};

pub const Size = struct {
    w: f32 = 0,
    h: f32 = 0,
};

pub const Rect = struct {
    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,

    pub fn contains(r: Rect, p: Point) bool {
        return p.x >= r.x and p.y >= r.y and p.x < r.x + r.w and p.y < r.y + r.h;
    }

    pub fn center(r: Rect) Point {
        return .{ .x = r.x + r.w / 2, .y = r.y + r.h / 2 };
    }

    /// The overlap of two rectangles; empty (zero size) when they don't meet.
    pub fn intersect(a: Rect, b: Rect) Rect {
        const x0 = @max(a.x, b.x);
        const y0 = @max(a.y, b.y);
        const x1 = @min(a.x + a.w, b.x + b.w);
        const y1 = @min(a.y + a.h, b.y + b.h);
        return .{ .x = x0, .y = y0, .w = @max(0, x1 - x0), .h = @max(0, y1 - y0) };
    }

    pub fn isEmpty(r: Rect) bool {
        return r.w <= 0 or r.h <= 0;
    }
};

pub const Edges = struct {
    top: f32 = 0,
    right: f32 = 0,
    bottom: f32 = 0,
    left: f32 = 0,

    pub fn all(v: f32) Edges {
        return .{ .top = v, .right = v, .bottom = v, .left = v };
    }

    pub fn xy(x: f32, y: f32) Edges {
        return .{ .top = y, .right = x, .bottom = y, .left = x };
    }

    pub fn horizontal(e: Edges) f32 {
        return e.left + e.right;
    }

    pub fn vertical(e: Edges) f32 {
        return e.top + e.bottom;
    }
};

/// `auto`: the content's size. `fill`: on the parent's main axis, a share of the free room
/// (as `flex: 1 1 0`); on its cross axis, the parent's inner size.
pub const Length = union(enum) {
    auto,
    px: f32,
    fill,
};

pub const Direction = enum { row, column };
pub const Align = enum { start, center, end, stretch };
pub const Justify = enum { start, center, end, space_between };
pub const Layer = enum { main, overlay };
/// The axes a box scrolls its children along. A scrolling box clips its children.
pub const Scroll = enum {
    none,
    x,
    y,
    both,

    pub fn hasX(s: Scroll) bool {
        return s == .x or s == .both;
    }

    pub fn hasY(s: Scroll) bool {
        return s == .y or s == .both;
    }
};

pub const Shadow = struct {
    color: Color,
    /// Gaussian standard deviation, points.
    blur: f32 = 8,
    x: f32 = 0,
    y: f32 = 2,
};

pub const Style = struct {
    direction: Direction = .column,
    width: Length = .auto,
    height: Length = .auto,
    min_width: f32 = 0,
    min_height: f32 = 0,
    max_width: f32 = std.math.inf(f32),
    max_height: f32 = std.math.inf(f32),
    padding: Edges = .{},
    gap: f32 = 0,
    /// Share of free main-axis room. `fill` on the main axis implies 1 when this is 0.
    grow: f32 = 0,
    /// Share of a main-axis shortfall, weighted by the box's base size. null: boxes whose
    /// height depends on their width (wrapping text) shrink, others keep their content size.
    shrink: ?f32 = null,
    align_items: Align = .stretch,
    justify: Justify = .start,
    background: ?Color = null,
    border: ?Color = null,
    border_width: f32 = 1,
    radius: f32 = 0,
    shadow: ?Shadow = null,
    /// Children are clipped to this box's padding box.
    clip: bool = false,
    /// Placed at `offset` inside the parent's content box, out of the flow.
    absolute: bool = false,
    offset: Point = .{},
    /// `overlay` boxes paint after the main layer and are not clipped by their ancestors.
    layer: Layer = .main,
    /// Children laid out at their full size and moved by the box's scroll offset.
    scroll: Scroll = .none,
    follow_scroll_end_y: bool = false,
    reveal_scroll_end_y: bool = false,
};

test "rect intersect and contains" {
    const a: Rect = .{ .x = 0, .y = 0, .w = 10, .h = 10 };
    const b: Rect = .{ .x = 5, .y = 5, .w = 10, .h = 10 };
    const i = a.intersect(b);
    try std.testing.expectEqual(Rect{ .x = 5, .y = 5, .w = 5, .h = 5 }, i);
    try std.testing.expect(a.contains(.{ .x = 0, .y = 0 }));
    try std.testing.expect(!a.contains(.{ .x = 10, .y = 5 }));
    const far: Rect = .{ .x = 20, .y = 20, .w = 1, .h = 1 };
    try std.testing.expect(a.intersect(far).isEmpty());
}

test "color hex and premultiply" {
    const c = Color.hex(0xff8000).withAlpha(0.5);
    try std.testing.expectEqual([4]f32{ 0.5, 0.5 * 128.0 / 255.0, 0, 0.5 }, c.premul());
}
