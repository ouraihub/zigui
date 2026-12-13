//! Sampled curves and watertight profile primitives. All returned allocations belong to the caller.

const std = @import("std");
const mesh = @import("zigui_forma_mesh");
const Vec3 = mesh.Vec3;
const Allocator = std.mem.Allocator;
const types = @import("profile_types.zig");
const Point = types.Point;
const float = types.float;
const finite = std.math.isFinite;
const clamp = std.math.clamp;
const sweeps = @import("profile_sweep.zig");

/// Validation and construction errors for samples and solids.
pub const Error = types.Error;
/// Revolve a radius/elevation profile about Z.
pub const revolve = @import("profile_revolve.zig").revolve;
/// Sweep a circular profile along a path.
pub const tube = sweeps.tube;
/// Sweep a tube along an elliptical arc in the XZ plane.
pub const arcTube = sweeps.arcTube;
/// Sweep a polygon with optional taper and twist.
pub const sweep = sweeps.sweep;
/// Extrude an XY polygon with optional holes between two elevations.
pub const extrude2d = @import("profile_extrude.zig").extrude2d;
/// Extrude a centered CAD label above the XY plane.
pub const text3d = @import("profile_text.zig").text3d;

fn checkCtrl(ctrl: []const Vec3, limit: usize) Error!void {
    if (ctrl.len < 2) return error.TooFewControlPoints;
    if (ctrl.len > limit) return error.TooManyControlPoints;
    for (ctrl) |p| if (!p.isFinite()) return error.NonFinitePoint;
}

/// De Casteljau, including both endpoints.
pub fn bezier(gpa: Allocator, ctrl: []const Vec3, requested: usize) Error![]Vec3 {
    try checkCtrl(ctrl, 64);
    const segs = clamp(requested, 4, 128);
    const out = try gpa.alloc(Vec3, segs + 1);
    errdefer gpa.free(out);
    var work: [64]Vec3 = undefined;
    out[0] = ctrl[0];
    out[segs] = ctrl[ctrl.len - 1];
    for (1..segs) |i| {
        const t = float(i) / float(segs);
        @memcpy(work[0..ctrl.len], ctrl);
        var n = ctrl.len - 1;
        while (n > 0) : (n -= 1) {
            for (0..n) |j| work[j] = work[j].scale(1 - t).add(work[j + 1].scale(t));
        }
        if (!work[0].isFinite()) return error.NonFinitePoint;
        out[i] = work[0];
    }
    return out;
}

/// Clamped uniform knots; omitted weights default to 1, supplied weights floor at 1e-6.
pub fn nurbs(
    gpa: Allocator,
    ctrl: []const Vec3,
    weights: ?[]const f64,
    degree: usize,
    requested: usize,
) Error![]Vec3 {
    try checkCtrl(ctrl, 128);
    const n = ctrl.len;
    const p = clamp(degree, 1, @min(n - 1, 5));
    const segs = clamp(requested, 4, 128);
    const w = weights orelse &.{};
    for (w) |v| if (!finite(v)) return error.NonFiniteWeight;

    var knots: [128 + 5 + 1]f64 = undefined;
    for (knots[0 .. n + p + 1], 0..) |*k, i|
        k.* = if (i <= p) 0 else if (i >= n) 1 else float(i - p) / float(n - p);
    const out = try gpa.alloc(Vec3, segs + 1);
    errdefer gpa.free(out);
    out[0] = ctrl[0];
    out[segs] = ctrl[n - 1];
    var basis: [128]f64 = undefined;
    for (1..segs) |s| {
        const u = float(s) / float(segs);
        for (basis[0..n], 0..) |*b, i| b.* = if (u >= knots[i] and u < knots[i + 1]) 1 else 0;
        for (1..p + 1) |d| {
            // A left-to-right update leaves the next degree-(d-1) entry unread until needed.
            for (basis[0..n], 0..) |*b, i| {
                const a = knots[i + d] - knots[i];
                const c = knots[i + d + 1] - knots[i + 1];
                b.* = (if (a > 0) (u - knots[i]) / a * b.* else 0) +
                    (if (i + 1 < n and c > 0) (knots[i + d + 1] - u) / c * basis[i + 1] else 0);
            }
        }
        var sum: f64 = 0;
        for (basis[0..n], 0..) |*b, i| {
            b.* *= if (i < w.len) @max(w[i], 1e-6) else 1;
            sum += b.*;
        }
        if (!finite(sum) or sum <= 0) return error.NonFiniteWeight;
        var point = Vec3.zero;
        for (ctrl, basis[0..n]) |v, b| point = point.add(v.scale(b / sum));
        if (!point.isFinite()) return error.NonFinitePoint;
        out[s] = point;
    }
    return out;
}

test "concave extrude2d preserves multiple hole boundaries and reversed elevations" {
    const gpa = std.testing.allocator;
    const outer: []const Point = &.{
        .{ 0, 0 },
        .{ 6, 0 },
        .{ 6, 3 },
        .{ 4, 3 },
        .{ 4, 5 },
        .{ 0, 5 },
    };
    const a: []const Point = &.{ .{ 1, 1 }, .{ 1, 2 }, .{ 2, 2 }, .{ 2, 1 } };
    const b: []const Point = &.{ .{ 4.5, 0.5 }, .{ 5.5, 0.5 }, .{ 5.5, 2 }, .{ 4.5, 2 } };
    var m = try extrude2d(gpa, outer, &.{ a, b }, 3, 1, 42);
    defer m.deinit(gpa);
    var inv = try mesh.Invariants.compute(gpa, &m);
    defer inv.deinit(gpa);
    try std.testing.expect(inv.watertight and inv.consistent_winding and inv.degenerate_faces == 0);
    try std.testing.expectEqual(@as(i64, 2), inv.genus);
    try std.testing.expectApproxEqAbs(@as(f64, 47), inv.signed_volume, 1e-12);
    try std.testing.expectEqual(@as(f64, 1), inv.bbox_min[2]);
    try std.testing.expectEqual(@as(f64, 3), inv.bbox_max[2]);
    try std.testing.expectError(error.InvalidPolygon, extrude2d(gpa, outer, &.{ a, a }, 1, 3, 42));
}

test "weighted clamped spline pulls toward the heavy control point" {
    const gpa = std.testing.allocator;
    const points = [_]Vec3{ .init(0, 0, 0), .init(1, 1, 0), .init(2, 0, 0) };
    const bspline = try nurbs(gpa, &points, null, 2, 4);
    defer gpa.free(bspline);
    const rational = try nurbs(gpa, &points, &.{ 1, 3, 1 }, 5, 4);
    defer gpa.free(rational);
    try std.testing.expect(rational[0].eql(points[0]) and rational[4].eql(points[2]));
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), bspline[2].y, 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 0.75), rational[2].y, 1e-12);
}
