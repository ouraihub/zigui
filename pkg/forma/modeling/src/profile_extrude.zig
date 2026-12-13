//! XY profile extrusion, visibility bridges and triangulation of perforated caps.

const std = @import("std");
const mesh = @import("zigui_forma_mesh");
const Mesh = mesh.Mesh;
const Vec3 = mesh.Vec3;
const Allocator = std.mem.Allocator;
const types = @import("profile_types.zig");
const Point = types.Point;
const Error = types.Error;
const finite = std.math.isFinite;
const planar = @import("profile_polygon.zig");
const polygon = planar.polygon;
const sideOf = planar.sideOf;
const inside = planar.inside;
const onSegment = planar.onSegment;
const intersects = planar.intersects;

const Loop = struct {
    points: []const Point,
    base: u32,
    rightmost: usize,

    fn fartherRight(_: void, a: Loop, b: Loop) bool {
        const x = a.points[a.rightmost][0];
        const y = b.points[b.rightmost][0];
        return if (x == y) a.base < b.base else x > y;
    }
};

fn xy(verts: []const Vec3, id: u32) Point {
    return .{ verts[id].x, verts[id].y };
}

fn inCone(a: Point, b: Point, c: Point, p: Point) bool {
    const l = sideOf(a, b, p) > 0;
    const r = sideOf(b, c, p) > 0;
    return if (sideOf(a, b, c) >= 0) l and r else l or r;
}

fn bridgeBlocked(verts: []const Vec3, a: u32, b: u32, c: u32, d: u32) bool {
    if (a == c or a == d or b == c or b == d) {
        // Sharing one endpoint is fine, except when an edge overlaps the bridge.
        const shared = if (a == c or a == d) a else b;
        const p = xy(verts, shared);
        const q = xy(verts, if (a == shared) b else a);
        const r = xy(verts, if (c == shared) d else c);
        return onSegment(p, q, r) or onSegment(p, r, q);
    }
    return intersects(xy(verts, a), xy(verts, b), xy(verts, c), xy(verts, d));
}

/// Bridge a clockwise hole into the current CCW cap outline, duplicating shared indices.
fn bridge(
    gpa: Allocator,
    verts: []const Vec3,
    stitched: *std.ArrayList(u32),
    outer: Loop,
    holes: []const Loop,
    hole: Loop,
) Error!void {
    const a = hole.base + 2 * @as(u32, @intCast(hole.rightmost));
    const p = xy(verts, a);
    const ring = stitched.items;
    var best: ?usize = null;
    var best_score = std.math.inf(f64);
    candidates: for (ring, 0..) |b, i| {
        const q = xy(verts, b);
        const prev = xy(verts, ring[(i + ring.len - 1) % ring.len]);
        const next = xy(verts, ring[(i + 1) % ring.len]);
        if (!inCone(prev, q, next, p)) continue;
        const mid: Point = .{ p[0] * 0.5 + q[0] * 0.5, p[1] * 0.5 + q[1] * 0.5 };
        if (!inside(outer.points, mid)) continue;
        for (holes) |loop| {
            if (inside(loop.points, mid)) continue :candidates;
            for (0..loop.points.len) |k| {
                const c = loop.base + 2 * @as(u32, @intCast(k));
                const d = loop.base + 2 * @as(u32, @intCast((k + 1) % loop.points.len));
                if (bridgeBlocked(verts, a, b, c, d)) continue :candidates;
            }
        }
        for (ring, 0..) |c, k|
            if (bridgeBlocked(verts, a, b, c, ring[(k + 1) % ring.len])) continue :candidates;
        const penalty: f64 = if (q[0] < p[0]) @sqrt(10.0) else 1;
        const score = std.math.hypot(q[0] - p[0], q[1] - p[1]) * penalty;
        if (score < best_score) {
            best = i;
            best_score = score;
        }
    }
    const i = best orelse return error.InvalidPolygon;
    const b = ring[i];
    const n = hole.points.len;
    const insertion = try stitched.addManyAt(gpa, i + 1, n + 2);
    for (insertion[0 .. n + 1], 0..) |*id, k|
        id.* = hole.base + 2 * @as(u32, @intCast((hole.rightmost + k) % n));
    insertion[n + 1] = b;
}

fn capTriangle(
    m: *Mesh,
    gpa: Allocator,
    a: u32,
    b: u32,
    c: u32,
    bottom: Mesh.TagId,
    top: Mesh.TagId,
    op_id: u32,
) Error!void {
    _ = try m.addFace(gpa, &.{ a + 1, b + 1, c + 1 }, op_id, top);
    _ = try m.addFace(gpa, &.{ a, c, b }, op_id, bottom);
}

fn closeHoled(
    m: *Mesh,
    gpa: Allocator,
    poly: *std.ArrayList(u32),
    bottom: Mesh.TagId,
    top: Mesh.TagId,
    op_id: u32,
) Error!void {
    // Unlike a single Mesh face, a weakly simple cap has repeated indices at bridges.
    // Do not fall back to a fan: that would fill holes or cross the outline.
    const verts = m.verts.items;
    while (poly.items.len > 3) {
        const ring = poly.items;
        const ear = ears: for (ring, 0..) |b, i| {
            const a = ring[(i + ring.len - 1) % ring.len];
            const c = ring[(i + 1) % ring.len];
            const p = xy(verts, a);
            const q = xy(verts, b);
            const r = xy(verts, c);
            if (sideOf(p, q, r) <= 0) continue;
            for (ring) |id| {
                if (id == a or id == b or id == c) continue;
                const v = xy(verts, id);
                if (sideOf(p, q, v) >= 0 and sideOf(q, r, v) >= 0 and sideOf(r, p, v) >= 0)
                    continue :ears;
            }
            try capTriangle(m, gpa, a, b, c, bottom, top, op_id);
            break i;
        } else return error.InvalidPolygon;
        _ = poly.orderedRemove(ear);
    }
    const a, const b, const c = poly.items[0..3].*;
    if (sideOf(xy(verts, a), xy(verts, b), xy(verts, c)) <= 0) return error.InvalidPolygon;
    try capTriangle(m, gpa, a, b, c, bottom, top, op_id);
}

/// Extrude an XY polygon with optional non-touching interior holes between two elevations.
pub fn extrude2d(
    gpa: Allocator,
    outer: []const Point,
    holes: []const []const Point,
    z0: f64,
    z1: f64,
    op_id: u32,
) Error!Mesh {
    if (holes.len > 32) return error.TooManyHoles;
    if (!finite(z0) or !finite(z1) or !finite(z1 - z0) or @abs(z1 - z0) <= 1e-9)
        return error.InvalidDimension;
    const lo = @min(z0, z1);
    const hi = @max(z0, z1);
    var count: usize = outer.len;
    for (holes) |h| count = std.math.add(usize, count, h.len) catch return error.MeshTooLarge;
    if (count > std.math.maxInt(u32) / 12 - 64) return error.MeshTooLarge;

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const scratch = arena.allocator();
    var loops: [33]Loop = undefined;
    var m: Mesh = .empty;
    errdefer m.deinit(gpa);
    const sides = try m.internTag(gpa, "side");
    const inner = if (holes.len != 0) try m.internTag(gpa, "hole") else sides;
    for (loops[0 .. holes.len + 1], 0..) |*loop, i| {
        const pts = try polygon(scratch, if (i == 0) outer else holes[i - 1], i > 0);
        const base: u32 = @intCast(m.verts.items.len);
        var rightmost: usize = 0;
        if (i > 0) {
            if (!inside(loops[0].points, pts[0])) return error.InvalidPolygon;
            for (loops[0..i], 0..) |other, k| {
                if (k > 0 and (inside(other.points, pts[0]) or inside(pts, other.points[0])))
                    return error.InvalidPolygon;
                for (pts, 0..) |a, j| for (other.points, 0..) |b, l| {
                    const next = other.points[(l + 1) % other.points.len];
                    if (intersects(a, pts[(j + 1) % pts.len], b, next))
                        return error.InvalidPolygon;
                };
            }
        }
        for (pts, 0..) |p, j| {
            if (p[0] >= pts[rightmost][0]) rightmost = j;
            _ = try m.addVert(gpa, .init(p[0], p[1], lo));
            _ = try m.addVert(gpa, .init(p[0], p[1], hi));
        }
        loop.* = .{ .points = pts, .base = base, .rightmost = rightmost };
        for (0..pts.len) |j| {
            const a = base + 2 * @as(u32, @intCast(j));
            const b = base + 2 * @as(u32, @intCast((j + 1) % pts.len));
            _ = try m.addFace(gpa, &.{ a, b, b + 1, a + 1 }, op_id, if (i == 0) sides else inner);
        }
    }
    const bottom = try m.internTag(gpa, "bottom");
    const top = try m.internTag(gpa, "top");
    if (holes.len == 0) {
        _ = try m.addRingFace(gpa, 0, loops[0].points.len, 2, true, op_id, bottom);
        _ = try m.addRingFace(gpa, 1, loops[0].points.len, 2, false, op_id, top);
    } else {
        // Visibility search and ear clipping target small CAD outlines, not large imports.
        const inner_loops = loops[1 .. holes.len + 1];
        std.mem.sortUnstable(Loop, inner_loops, {}, Loop.fartherRight);
        var stitched = try std.ArrayList(u32).initCapacity(scratch, count + 2 * holes.len);
        for (0..loops[0].points.len) |j| stitched.appendAssumeCapacity(2 * @as(u32, @intCast(j)));
        for (inner_loops) |hole|
            try bridge(scratch, m.verts.items, &stitched, loops[0], inner_loops, hole);
        try closeHoled(&m, gpa, &stitched, bottom, top, op_id);
    }
    return m;
}
