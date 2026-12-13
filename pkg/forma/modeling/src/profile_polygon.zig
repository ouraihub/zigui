//! Validation and winding of simple XY profiles for sweeps and extrusions.

const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("profile_types.zig");
const Point = types.Point;
const Error = types.Error;
const finite = std.math.isFinite;

fn cross(a: Point, b: Point, c: Point) f64 {
    return (b[0] - a[0]) * (c[1] - a[1]) - (b[1] - a[1]) * (c[0] - a[0]);
}

/// Signed side of the directed edge AB, with a relative collinearity tolerance.
pub fn sideOf(a: Point, b: Point, c: Point) i8 {
    const ux = b[0] - a[0];
    const uy = b[1] - a[1];
    const vx = c[0] - a[0];
    const vy = c[1] - a[1];
    const left = ux * vy;
    const right = uy * vx;
    const tol = (@abs(left) + @abs(right)) * 1e-14;
    return if (left - right > tol) 1 else if (right - left > tol) -1 else 0;
}

/// True when P lies on the closed segment AB.
pub fn onSegment(a: Point, b: Point, p: Point) bool {
    return p[0] >= @min(a[0], b[0]) and p[0] <= @max(a[0], b[0]) and
        p[1] >= @min(a[1], b[1]) and p[1] <= @max(a[1], b[1]) and sideOf(a, b, p) == 0;
}

/// Test two closed segments, including tangencies and overlaps.
pub fn intersects(a: Point, b: Point, c: Point, d: Point) bool {
    return (sideOf(a, b, c) * sideOf(a, b, d) < 0 and sideOf(c, d, a) * sideOf(c, d, b) < 0) or
        onSegment(a, b, c) or onSegment(a, b, d) or onSegment(c, d, a) or onSegment(c, d, b);
}

/// Strict point containment. Points on the boundary are outside.
pub fn inside(loop: []const Point, p: Point) bool {
    var parity = false;
    for (loop, 0..) |a, i| {
        const b = loop[(i + 1) % loop.len];
        if (onSegment(a, b, p)) return false;
        if ((a[1] > p[1]) != (b[1] > p[1]) and
            a[0] + (b[0] - a[0]) * ((p[1] - a[1]) / (b[1] - a[1])) > p[0]) parity = !parity;
    }
    return parity;
}

/// Validate a simple loop and return an owned copy in the requested winding.
pub fn polygon(gpa: Allocator, input: []const Point, clockwise: bool) Error![]Point {
    const repeated = input.len > 1 and std.meta.eql(input[0], input[input.len - 1]);
    const n = if (repeated) input.len - 1 else input.len;
    if (n < 3) return error.InvalidPolygon;
    const points = input[0..n];
    var area: f64 = 0;
    for (points, 0..) |a, i| {
        if (!finite(a[0]) or !finite(a[1])) return error.NonFinitePoint;
        const next = (i + 1) % n;
        const b = points[next];
        if (std.meta.eql(a, b)) return error.InvalidPolygon;
        // Adjacent edges may share their vertex, but must not double back along one another.
        const c = points[(next + 1) % n];
        if (onSegment(a, b, c) or onSegment(b, c, a)) return error.InvalidPolygon;
        area += cross(points[0], a, b);
        for (@min(i + 2, n)..n) |j| {
            if (i == 0 and j + 1 == n) continue;
            if (intersects(a, b, points[j], points[(j + 1) % n])) return error.InvalidPolygon;
        }
    }
    if (!finite(area) or area == 0) return error.InvalidPolygon;
    const result = try gpa.dupe(Point, points);
    if ((area < 0) != clockwise) std.mem.reverse(Point, result);
    return result;
}
