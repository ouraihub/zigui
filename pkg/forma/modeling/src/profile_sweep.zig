//! Parallel-transport frames and tube or polygon rings along a path.

const std = @import("std");
const mesh = @import("zigui_forma_mesh");
const Mesh = mesh.Mesh;
const Vec3 = mesh.Vec3;
const Allocator = std.mem.Allocator;
const types = @import("profile_types.zig");
const Point = types.Point;
const Error = types.Error;
const finite = std.math.isFinite;
const clamp = std.math.clamp;
const tau = 2 * std.math.pi;
const float = types.float;
const polygon = @import("profile_polygon.zig").polygon;

/// Sweep a circular cross section along an open or closed path.
pub fn tube(
    gpa: Allocator,
    points: []const Vec3,
    radius: f64,
    requested: usize,
    closed: bool,
    op_id: u32,
) Error!Mesh {
    if (!finite(radius) or radius <= 1e-9) return error.InvalidDimension;
    var profile: [64]Point = undefined;
    const segs = clamp(requested, 6, 64);
    for (profile[0..segs], 0..) |*p, j| {
        const angle = tau * float(j) / float(segs);
        p.* = .{ @cos(angle) * radius, @sin(angle) * radius };
    }
    return rail(gpa, profile[0..segs], points, closed, .unit_y, 1, 0, op_id, "tube");
}

/// Elliptical arc in the XZ plane. The center is part of the geometry, before caller rotation.
pub fn arcTube(
    gpa: Allocator,
    center: Vec3,
    rx: f64,
    rz: f64,
    start: f64,
    end: f64,
    radius: f64,
    arc_segs: usize,
    op_id: u32,
) Error!Mesh {
    const span = end - start;
    if (!center.isFinite() or !finite(rx) or !finite(rz) or @max(@abs(rx), @abs(rz)) <= 1e-9 or
        !finite(span) or @abs(span) <= 1e-6) return error.InvalidArc;
    const n = clamp(arc_segs, 4, 128);
    var points: [129]Vec3 = undefined;
    for (points[0 .. n + 1], 0..) |*point, i| {
        const angle = mesh.math.degToRad(start + span * (float(i) / float(n)));
        point.* = center.add(.init(rx * @cos(angle), 0, rz * @sin(angle)));
    }
    return tube(gpa, points[0 .. n + 1], radius, 12, false, op_id);
}

/// Parallel-transport sweep with ring-index-linear taper and twist (degrees).
pub fn sweep(
    gpa: Allocator,
    profile: []const Point,
    path: []const Vec3,
    scale_end: f64,
    twist: f64,
    closed: bool,
    op_id: u32,
) Error!Mesh {
    if (!finite(scale_end) or !finite(twist)) return error.InvalidDimension;
    const pts = try polygon(gpa, profile, false);
    defer gpa.free(pts);
    const advanced = @abs(scale_end - 1) > 1e-6 or @abs(twist) > 1e-6;
    return rail(
        gpa,
        pts,
        path,
        closed,
        if (advanced) .unit_y else .unit_z,
        if (advanced) clamp(scale_end, 0.05, 10) else 1,
        if (advanced) mesh.math.degToRad(twist) else 0,
        op_id,
        "sweep",
    );
}

fn rail(
    gpa: Allocator,
    profile: []const Point,
    input: []const Vec3,
    closed: bool,
    up: Vec3,
    scale_end: f64,
    twist: f64,
    op_id: u32,
    tag: []const u8,
) Error!Mesh {
    const repeated = closed and input.len > 2 and input[0].eql(input[input.len - 1]);
    const path = if (repeated) input[0 .. input.len - 1] else input;
    if (path.len < @as(usize, if (closed) 3 else 2)) return error.TooFewPathPoints;
    if (path.len > 256) return error.TooManyPathPoints;
    if (profile.len > std.math.maxInt(u32) / 4 / (path.len + 1)) return error.MeshTooLarge;
    const pairs = if (closed) path.len else path.len - 1;
    for (path) |p| if (!p.isFinite()) return error.NonFinitePoint;
    for (0..pairs) |i| {
        if (path[i].sub(path[(i + 1) % path.len]).len() <= 1e-15) return error.DuplicatePathPoint;
    }
    var m: Mesh = .empty;
    errdefer m.deinit(gpa);
    const n = profile.len;
    try m.reserve(gpa, n * path.len, n * pairs + 2, 4 * n * pairs + 2 * n);
    var prev = Vec3.zero;
    var normal = Vec3.zero;
    for (path, 0..) |point, i| {
        const lo = if (i > 0) i - 1 else if (closed) path.len - 1 else i;
        const hi = if (i + 1 < path.len) i + 1 else if (closed) 0 else i;
        const tangent = path[hi].sub(path[lo]).normalized();
        if (tangent.lenSq() < 1e-12 or !tangent.isFinite()) return error.ReversingPath;
        if (i == 0) {
            normal = tangent.cross(if (@abs(tangent.dot(up)) < 0.9) up else .unit_x).normalized();
        } else {
            const axis = prev.cross(tangent);
            const sin = axis.len();
            const cos = clamp(prev.dot(tangent), -1, 1);
            if (sin > 1e-9) {
                const k = axis.div(sin);
                normal = normal.scale(cos)
                    .add(k.cross(normal).scale(sin))
                    .add(k.scale(k.dot(normal) * (1 - cos)))
                    .normalized();
            } else if (cos < 0) return error.ReversingPath;
        }
        const binormal = tangent.cross(normal).normalized();
        prev = tangent;
        const t = float(i) / float(path.len - 1);
        const scale = 1 + (scale_end - 1) * t;
        const sin = @sin(twist * t);
        const cos = @cos(twist * t);
        for (profile) |p| {
            const v = point.add(normal.scale((p[0] * cos - p[1] * sin) * scale))
                .add(binormal.scale((p[0] * sin + p[1] * cos) * scale));
            if (!v.isFinite()) return error.NonFinitePoint;
            _ = try m.addVert(gpa, v);
        }
    }
    const side = try m.internTag(gpa, tag);
    for (0..pairs) |i| {
        const a: u32 = @intCast(i * n);
        const b: u32 = @intCast(((i + 1) % path.len) * n);
        for (0..n) |j| {
            const u: u32 = @intCast(j);
            const v: u32 = @intCast((j + 1) % n);
            _ = try m.addFace(gpa, &.{ a + v, b + v, b + u, a + u }, op_id, side);
        }
    }
    if (!closed) {
        _ = try m.addRingFace(gpa, 0, n, 1, true, op_id, try m.internTag(gpa, "cap_start"));
        const end: u32 = @intCast(n * (path.len - 1));
        _ = try m.addRingFace(gpa, end, n, 1, false, op_id, try m.internTag(gpa, "cap_end"));
    }
    return m;
}
