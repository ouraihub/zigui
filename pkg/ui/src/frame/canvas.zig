//! A box to draw in: lines, polylines, triangles, polygons, circles, rounded rectangles and
//! text, at points within the box, clipped to it. Shapes are kept for the frame only. Unlike
//! nanoui's canvas it draws text too, so a chart's ticks and labels live in the chart.
//!
//!     const cv = ui.canvas(c, .{ .width = .fill, .height = .{ .px = 200 } });
//!     cv.polyline(&points, .{ .width = 2, .color = c.theme.accent });
//!     cv.text(.{ .x = 4, .y = 4 }, "100", .{}, c.theme.muted);
const std = @import("std");
const types = @import("../core/types.zig");
const text_mod = @import("../text/system.zig");
const context = @import("context.zig");
const Context = context.Context;
const Point = types.Point;
const Color = types.Color;

pub const Stroke = struct {
    width: f32 = 1,
    color: Color,
    /// A dash's length and the gap after it, points; null draws a solid line.
    dash: ?[2]f32 = null,
};

pub const Shape = union(enum) {
    segment: struct { a: Point, b: Point, stroke: Stroke, phase: f32 },
    /// `smooth`: edges to anti-alias (1 a→b, 2 b→c, 4 c→a).
    triangle: struct { a: Point, b: Point, p: Point, color: Color, smooth: u3 },
    rect: struct { r: types.Rect, color: Color, radius: f32 },
    ring: struct { center: Point, r: f32, width: f32, color: Color },
    text: struct { at: Point, str: []const u8, style: text_mod.TextStyle, color: Color },
    glyph: struct { glyph: text_mod.Glyph, at: Point, color: Color },
};

pub const Canvas = struct {
    c: *Context,
    shapes: std.ArrayList(Shape) = .empty,
    /// The box's size in the last layout; zero in the first frame it appears.
    size: types.Size = .{},

    fn add(cv: *Canvas, s: Shape) void {
        cv.shapes.append(cv.c.alloc(), s) catch context.oom();
    }

    pub fn line(cv: *Canvas, a: Point, b: Point, s: Stroke) void {
        cv.add(.{ .segment = .{ .a = a, .b = b, .stroke = s, .phase = 0 } });
    }

    /// Lines through `points` in turn; a dash pattern carries on round each corner.
    pub fn polyline(cv: *Canvas, points: []const Point, s: Stroke) void {
        var along: f32 = 0;
        if (points.len < 2) return;
        for (points[0 .. points.len - 1], points[1..]) |a, b| {
            cv.add(.{ .segment = .{ .a = a, .b = b, .stroke = s, .phase = along } });
            along += std.math.hypot(b.x - a.x, b.y - a.y);
        }
    }

    pub fn triangle(cv: *Canvas, a: Point, b: Point, p: Point, color: Color) void {
        cv.add(.{ .triangle = .{ .a = a, .b = b, .p = p, .color = color, .smooth = 7 } });
    }

    /// A simple polygon (no holes, either winding), filled; its outline anti-aliased and the
    /// diagonals inside it left hard so neighboring triangles meet without a seam.
    pub fn fill(cv: *Canvas, points: []const Point, color: Color) void {
        const tris = triangulate(cv.c.alloc(), points) catch context.oom();
        for (tris) |t| cv.add(.{ .triangle = .{
            .a = points[t.v[0]],
            .b = points[t.v[1]],
            .p = points[t.v[2]],
            .color = color,
            .smooth = t.smooth,
        } });
    }

    pub fn rect(cv: *Canvas, r: types.Rect, color: Color, radius: f32) void {
        cv.add(.{ .rect = .{ .r = r, .color = color, .radius = radius } });
    }

    pub fn circle(cv: *Canvas, center: Point, r: f32, color: Color) void {
        cv.rect(.{ .x = center.x - r, .y = center.y - r, .w = 2 * r, .h = 2 * r }, color, r);
    }

    pub fn ring(cv: *Canvas, center: Point, r: f32, width: f32, color: Color) void {
        cv.add(.{ .ring = .{ .center = center, .r = r, .width = width, .color = color } });
    }

    /// One line of text whose top-left corner is `at`. `str` must outlive the frame.
    pub fn text(
        cv: *Canvas,
        at: Point,
        str: []const u8,
        style: text_mod.TextStyle,
        color: Color,
    ) void {
        cv.add(.{ .text = .{ .at = at, .str = str, .style = style, .color = color } });
    }

    /// Paint a printable ASCII secret without retaining its text in a node or shaping it as a run.
    pub fn secretAscii(cv: *Canvas, bytes: []const u8, max_width: f32, style: text_mod.TextStyle, color: Color) void {
        const c = cv.c;
        var x: f32 = 0;
        for (0..bytes.len) |i| {
            if (x >= max_width) break;
            const ch = bytes[i..][0..1];
            const glyphs = c.text.shapeLine(c.alloc(), ch, style, c.scale) catch |err| switch (err) {
                error.AtlasFull => {
                    c.changed = true;
                    return;
                },
                error.OutOfMemory => context.oom(),
            };
            for (glyphs) |g| cv.add(.{ .glyph = .{ .glyph = g, .at = .{ .x = x, .y = 0 }, .color = color } });
            x += c.text.width(ch, style);
        }
    }

    pub fn textWidth(cv: *Canvas, str: []const u8, style: text_mod.TextStyle) f32 {
        return cv.c.text.width(str, style);
    }
};

/// A box to draw in, sized and placed by `style`.
pub fn canvas(c: *Context, style: types.Style) *Canvas {
    const cv = c.alloc().create(Canvas) catch context.oom();
    cv.* = .{ .c = c };
    const i = c.leaf(style, .{ .canvas = cv });
    if (c.rectOf(c.node(i).id)) |r| cv.size = .{ .w = r.w, .h = r.h };
    return cv;
}

pub const Triangle = struct {
    v: [3]u32,
    smooth: u3,
};

/// Ear clipping, O(n²): enough for chart areas and pie slices.
pub fn triangulate(a: std.mem.Allocator, points: []const Point) std.mem.Allocator.Error![]Triangle {
    const n = points.len;
    if (n < 3) return &.{};
    var area: f32 = 0;
    for (points, 0..) |p, i| {
        const q = points[(i + 1) % n];
        area += p.x * q.y - q.x * p.y;
    }
    const ccw = area > 0;
    var idx = try a.alloc(u32, n);
    for (idx, 0..) |*v, i| v.* = @intCast(i);
    var out: std.ArrayList(Triangle) = .empty;
    var m = n;
    var guard: usize = 0;
    var i: usize = 0;
    while (m > 3 and guard < 2 * m) : (guard += 1) {
        const ia = idx[(i + m - 1) % m];
        const ib = idx[i % m];
        const ic = idx[(i + 1) % m];
        if (isEar(points, idx[0..m], ia, ib, ic, ccw)) {
            try out.append(a, .{ .v = .{ ia, ib, ic }, .smooth = edgeMask(n, ia, ib, ic) });
            std.mem.copyForwards(u32, idx[i % m .. m - 1], idx[i % m + 1 .. m]);
            m -= 1;
            guard = 0;
        } else i += 1;
    }
    if (m == 3) try out.append(a, .{
        .v = .{ idx[0], idx[1], idx[2] },
        .smooth = edgeMask(n, idx[0], idx[1], idx[2]),
    });
    return out.toOwnedSlice(a);
}

/// Edges of triangle a→b→c that lie on the polygon's outline (consecutive vertices).
fn edgeMask(n: usize, a: u32, b: u32, p: u32) u3 {
    var mask: u3 = 0;
    if (adjacent(n, a, b)) mask |= 1;
    if (adjacent(n, b, p)) mask |= 2;
    if (adjacent(n, p, a)) mask |= 4;
    return mask;
}

fn adjacent(n: usize, a: u32, b: u32) bool {
    return (a + 1) % n == b or (b + 1) % n == a;
}

fn cross(o: Point, a: Point, b: Point) f32 {
    return (a.x - o.x) * (b.y - o.y) - (a.y - o.y) * (b.x - o.x);
}

fn isEar(pts: []const Point, idx: []const u32, ia: u32, ib: u32, ic: u32, ccw: bool) bool {
    const a = pts[ia];
    const b = pts[ib];
    const p = pts[ic];
    const turn = cross(a, b, p);
    if (if (ccw) turn <= 0 else turn >= 0) return false;
    for (idx) |v| {
        if (v == ia or v == ib or v == ic) continue;
        const q = pts[v];
        const d1 = cross(a, b, q);
        const d2 = cross(b, p, q);
        const d3 = cross(p, a, q);
        const inside = if (ccw)
            d1 >= 0 and d2 >= 0 and d3 >= 0
        else
            d1 <= 0 and d2 <= 0 and d3 <= 0;
        if (inside) return false;
    }
    return true;
}

test "a convex polygon splits into n - 2 triangles with only outline edges smoothed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const sq = [_]Point{ .{}, .{ .x = 10 }, .{ .x = 10, .y = 10 }, .{ .y = 10 } };
    const tris = try triangulate(arena.allocator(), &sq);
    try std.testing.expectEqual(@as(usize, 2), tris.len);
    var smoothed: u32 = 0;
    for (tris) |t| smoothed += @popCount(t.smooth);
    try std.testing.expectEqual(@as(u32, 4), smoothed); // four outline edges, one hard diagonal
}

test "a concave polygon keeps its notch empty" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // An L shape: area 300.
    const l = [_]Point{
        .{},                   .{ .x = 20 },          .{ .x = 20, .y = 10 },
        .{ .x = 10, .y = 10 }, .{ .x = 10, .y = 20 }, .{ .y = 20 },
    };
    const tris = try triangulate(arena.allocator(), &l);
    var area: f32 = 0;
    for (tris) |t| area += @abs(cross(l[t.v[0]], l[t.v[1]], l[t.v[2]])) / 2;
    try std.testing.expectApproxEqAbs(@as(f32, 300), area, 0.01);
}
