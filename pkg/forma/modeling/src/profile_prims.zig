//! Sampled curves and watertight profile primitives. All returned allocations belong to the caller.
const std = @import("std");
const mesh = @import("zigui_forma_mesh");
const Mesh = mesh.Mesh;
const Vec3 = mesh.Vec3;
const Allocator = std.mem.Allocator;
const Point = [2]f64;
const finite = std.math.isFinite;
const clamp = std.math.clamp;
const tau = 2 * std.math.pi;

pub const Error = Mesh.Error || error{
    InvalidDimension,
    TooFewControlPoints,
    TooManyControlPoints,
    NonFinitePoint,
    NonFiniteWeight,
    DegenerateProfile,
    TooFewPathPoints,
    TooManyPathPoints,
    DuplicatePathPoint,
    ReversingPath,
    InvalidArc,
    TooManyHoles,
    InvalidPolygon,
    EmptyText,
    TextTooLong,
    NoVisibleGlyphs,
    InvalidUtf8,
};

fn float(n: usize) f64 {
    return @floatFromInt(n);
}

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
pub fn nurbs(gpa: Allocator, ctrl: []const Vec3, weights: ?[]const f64, degree: usize, requested: usize) Error![]Vec3 {
    try checkCtrl(ctrl, 128);
    const n = ctrl.len;
    const p = clamp(degree, 1, @min(n - 1, 5));
    const segs = clamp(requested, 4, 128);
    const w = weights orelse &.{};
    for (w) |v| if (!finite(v)) return error.NonFiniteWeight;

    var knots: [128 + 5 + 1]f64 = undefined;
    for (knots[0 .. n + p + 1], 0..) |*k, i| k.* = if (i <= p) 0 else if (i >= n) 1 else float(i - p) / float(n - p);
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

fn near(a: Point, b: Point, eps: f64) bool {
    return std.math.hypot(a[0] - b[0], a[1] - b[1]) < eps;
}

/// Revolve (radius, z) points around Z. Open profiles close to the axis; repeated endpoints make a loop.
pub fn revolve(gpa: Allocator, profile: []const Point, requested: usize, op_id: u32) Error!Mesh {
    if (profile.len < 2) return error.DegenerateProfile;
    const segs = clamp(requested, 6, 128);
    if (profile.len > std.math.maxInt(u32) / (4 * segs) - 2) return error.MeshTooLarge;
    const cleaned = try gpa.alloc(Point, profile.len + 2);
    defer gpa.free(cleaned);
    var count: usize = 1;
    for (profile) |p| {
        if (!finite(p[0]) or !finite(p[1])) return error.NonFinitePoint;
        const next: Point = .{ if (p[0] <= 1e-7) 0 else p[0], p[1] };
        if (count > 1 and near(cleaned[count - 1], next, 1e-9)) continue;
        cleaned[count] = next;
        count += 1;
    }
    if (count < 3) return error.DegenerateProfile;
    const closed = near(cleaned[1], cleaned[count - 1], 1e-7);
    var start: usize = 1;
    if (closed) {
        count -= 1;
        if (count < 4) return error.DegenerateProfile;
    } else {
        if (cleaned[1][0] != 0) {
            start = 0;
            cleaned[0] = .{ 0, cleaned[1][1] };
        }
        if (cleaned[count - 1][0] != 0) {
            cleaned[count] = .{ 0, cleaned[count - 1][1] };
            count += 1;
        }
    }
    const pts = cleaned[start..count];
    const rings = try gpa.alloc(u32, pts.len);
    defer gpa.free(rings);
    var m: Mesh = .empty;
    errdefer m.deinit(gpa);
    const pairs = if (closed) pts.len else pts.len - 1;
    const side = try m.internTag(gpa, "profile");
    const cap = try m.internTag(gpa, "cap");
    for (pts, 0..) |p, i| {
        rings[i] = @intCast(m.verts.items.len);
        if (p[0] == 0) {
            // Segments on the axis have no area; do not emit unreferenced poles.
            if ((i > 0 or closed) and pts[(i + pts.len - 1) % pts.len][0] != 0 or
                (i + 1 < pts.len or closed) and pts[(i + 1) % pts.len][0] != 0)
                _ = try m.addVert(gpa, .init(0, 0, p[1]));
        } else {
            for (0..segs) |j| {
                const a = tau * float(j) / float(segs);
                _ = try m.addVert(gpa, .init(p[0] * @cos(a), p[0] * @sin(a), p[1]));
            }
        }
    }
    var volume_factor: f64 = 0;
    for (0..pairs) |i| {
        const next = (i + 1) % pts.len;
        const r0 = pts[i][0];
        const r1 = pts[next][0];
        if (r0 == 0 and r1 == 0) continue;
        // Each interval contributes the signed volume of a polygonal frustum.
        volume_factor += (pts[next][1] - pts[i][1]) * (r0 * r0 + r0 * r1 + r1 * r1);
        const a = rings[i];
        const b = rings[next];
        for (0..segs) |j| {
            const u: u32 = @intCast(j);
            const v: u32 = @intCast((j + 1) % segs);
            if (r0 == 0) {
                _ = try m.addFace(gpa, &.{ a, b + v, b + u }, op_id, cap);
            } else if (r1 == 0) {
                _ = try m.addFace(gpa, &.{ a + u, a + v, b }, op_id, cap);
            } else {
                _ = try m.addFace(gpa, &.{ a + u, a + v, b + v, b + u }, op_id, side);
            }
        }
    }
    if (!finite(volume_factor) or volume_factor == 0) return error.DegenerateProfile;
    if (volume_factor < 0) m.flipWinding();
    return m;
}

pub fn tube(gpa: Allocator, points: []const Vec3, radius: f64, requested: usize, closed: bool, op_id: u32) Error!Mesh {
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
pub fn arcTube(gpa: Allocator, center: Vec3, rx: f64, rz: f64, start: f64, end: f64, radius: f64, arc_segs: usize, op_id: u32) Error!Mesh {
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
pub fn sweep(gpa: Allocator, profile: []const Point, path: []const Vec3, scale_end: f64, twist: f64, closed: bool, op_id: u32) Error!Mesh {
    if (!finite(scale_end) or !finite(twist)) return error.InvalidDimension;
    const pts = try polygon(gpa, profile, false);
    defer gpa.free(pts);
    const advanced = @abs(scale_end - 1) > 1e-6 or @abs(twist) > 1e-6;
    return rail(gpa, pts, path, closed, if (advanced) .unit_y else .unit_z,
        if (advanced) clamp(scale_end, 0.05, 10) else 1, if (advanced) mesh.math.degToRad(twist) else 0, op_id, "sweep");
}

fn rail(gpa: Allocator, profile: []const Point, input: []const Vec3, closed: bool, up: Vec3, scale_end: f64, twist: f64, op_id: u32, tag: []const u8) Error!Mesh {
    const path = if (closed and input.len > 2 and input[0].eql(input[input.len - 1])) input[0 .. input.len - 1] else input;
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
                normal = normal.scale(cos).add(k.cross(normal).scale(sin)).add(k.scale(k.dot(normal) * (1 - cos))).normalized();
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
        _ = try m.addRingFace(gpa, @intCast(n * (path.len - 1)), n, 1, false, op_id, try m.internTag(gpa, "cap_end"));
    }
    return m;
}

fn cross(a: Point, b: Point, c: Point) f64 {
    return (b[0] - a[0]) * (c[1] - a[1]) - (b[1] - a[1]) * (c[0] - a[0]);
}

fn sideOf(a: Point, b: Point, c: Point) i8 {
    const ux = b[0] - a[0];
    const uy = b[1] - a[1];
    const vx = c[0] - a[0];
    const vy = c[1] - a[1];
    const left = ux * vy;
    const right = uy * vx;
    const tol = (@abs(left) + @abs(right)) * 1e-14;
    return if (left - right > tol) 1 else if (right - left > tol) -1 else 0;
}

fn onSegment(a: Point, b: Point, p: Point) bool {
    return p[0] >= @min(a[0], b[0]) and p[0] <= @max(a[0], b[0]) and
        p[1] >= @min(a[1], b[1]) and p[1] <= @max(a[1], b[1]) and sideOf(a, b, p) == 0;
}

fn intersects(a: Point, b: Point, c: Point, d: Point) bool {
    return (sideOf(a, b, c) * sideOf(a, b, d) < 0 and sideOf(c, d, a) * sideOf(c, d, b) < 0) or
        onSegment(a, b, c) or onSegment(a, b, d) or onSegment(c, d, a) or onSegment(c, d, b);
}

fn inside(loop: []const Point, p: Point) bool {
    var parity = false;
    for (loop, 0..) |a, i| {
        const b = loop[(i + 1) % loop.len];
        if (onSegment(a, b, p)) return false;
        if ((a[1] > p[1]) != (b[1] > p[1]) and
            a[0] + (b[0] - a[0]) * ((p[1] - a[1]) / (b[1] - a[1])) > p[0]) parity = !parity;
    }
    return parity;
}

fn polygon(gpa: Allocator, input: []const Point, clockwise: bool) Error![]Point {
    const n = if (input.len > 1 and std.meta.eql(input[0], input[input.len - 1])) input.len - 1 else input.len;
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
fn bridge(gpa: Allocator, verts: []const Vec3, stitched: *std.ArrayList(u32), outer: Loop, holes: []const Loop, hole: Loop) Error!void {
    const a = hole.base + 2 * @as(u32, @intCast(hole.rightmost));
    const p = xy(verts, a);
    const ring = stitched.items;
    var best: ?usize = null;
    var best_score = std.math.inf(f64);
    candidates: for (ring, 0..) |b, i| {
        const q = xy(verts, b);
        if (!inCone(xy(verts, ring[(i + ring.len - 1) % ring.len]), q, xy(verts, ring[(i + 1) % ring.len]), p)) continue;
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
        for (ring, 0..) |c, k| if (bridgeBlocked(verts, a, b, c, ring[(k + 1) % ring.len])) continue :candidates;
        const score = std.math.hypot(q[0] - p[0], q[1] - p[1]) * (if (q[0] < p[0]) @as(f64, @sqrt(10.0)) else 1);
        if (score < best_score) {
            best = i;
            best_score = score;
        }
    }
    const i = best orelse return error.InvalidPolygon;
    const b = ring[i];
    const n = hole.points.len;
    const insertion = try stitched.addManyAt(gpa, i + 1, n + 2);
    for (insertion[0 .. n + 1], 0..) |*id, k| id.* = hole.base + 2 * @as(u32, @intCast((hole.rightmost + k) % n));
    insertion[n + 1] = b;
}

fn capTriangle(m: *Mesh, gpa: Allocator, a: u32, b: u32, c: u32, bottom: Mesh.TagId, top: Mesh.TagId, op_id: u32) Error!void {
    _ = try m.addFace(gpa, &.{ a + 1, b + 1, c + 1 }, op_id, top);
    _ = try m.addFace(gpa, &.{ a, c, b }, op_id, bottom);
}

fn closeHoled(m: *Mesh, gpa: Allocator, poly: *std.ArrayList(u32), bottom: Mesh.TagId, top: Mesh.TagId, op_id: u32) Error!void {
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
                if (sideOf(p, q, v) >= 0 and sideOf(q, r, v) >= 0 and sideOf(r, p, v) >= 0) continue :ears;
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
pub fn extrude2d(gpa: Allocator, outer: []const Point, holes: []const []const Point, z0: f64, z1: f64, op_id: u32) Error!Mesh {
    if (holes.len > 32) return error.TooManyHoles;
    if (!finite(z0) or !finite(z1) or !finite(z1 - z0) or @abs(z1 - z0) <= 1e-9) return error.InvalidDimension;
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
                if (k > 0 and (inside(other.points, pts[0]) or inside(pts, other.points[0]))) return error.InvalidPolygon;
                for (pts, 0..) |a, j| for (other.points, 0..) |b, l| {
                    if (intersects(a, pts[(j + 1) % pts.len], b, other.points[(l + 1) % other.points.len])) return error.InvalidPolygon;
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
        // ponytail: visibility search and ear clipping are for small CAD outlines, not huge imported contours.
        const inner_loops = loops[1 .. holes.len + 1];
        std.mem.sortUnstable(Loop, inner_loops, {}, Loop.fartherRight);
        var stitched = try std.ArrayList(u32).initCapacity(scratch, count + 2 * holes.len);
        for (0..loops[0].points.len) |j| stitched.appendAssumeCapacity(2 * @as(u32, @intCast(j)));
        for (inner_loops) |hole| try bridge(scratch, m.verts.items, &stitched, loops[0], inner_loops, hole);
        try closeHoled(&m, gpa, &stitched, bottom, top, op_id);
    }
    return m;
}

// Reference 5 x 7 CAD label font, read left-to-right from the high bit of each row.
const glyphs = [_][7]u5{
    .{ 14, 17, 17, 31, 17, 17, 17 }, // A
    .{ 30, 17, 17, 30, 17, 17, 30 },
    .{ 15, 16, 16, 16, 16, 16, 15 },
    .{ 30, 17, 17, 17, 17, 17, 30 },
    .{ 31, 16, 16, 30, 16, 16, 31 },
    .{ 31, 16, 16, 30, 16, 16, 16 },
    .{ 15, 16, 16, 23, 17, 17, 14 },
    .{ 17, 17, 17, 31, 17, 17, 17 },
    .{ 31, 4, 4, 4, 4, 4, 31 },
    .{ 7, 2, 2, 2, 18, 18, 12 },
    .{ 17, 18, 20, 24, 20, 18, 17 },
    .{ 16, 16, 16, 16, 16, 16, 31 },
    .{ 17, 27, 21, 21, 17, 17, 17 },
    .{ 17, 25, 21, 19, 17, 17, 17 },
    .{ 14, 17, 17, 17, 17, 17, 14 },
    .{ 30, 17, 17, 30, 16, 16, 16 },
    .{ 14, 17, 17, 17, 21, 18, 13 },
    .{ 30, 17, 17, 30, 20, 18, 17 },
    .{ 15, 16, 16, 14, 1, 1, 30 },
    .{ 31, 4, 4, 4, 4, 4, 4 },
    .{ 17, 17, 17, 17, 17, 17, 14 },
    .{ 17, 17, 17, 17, 17, 10, 4 },
    .{ 17, 17, 17, 21, 21, 27, 17 },
    .{ 17, 17, 10, 4, 10, 17, 17 },
    .{ 17, 17, 10, 4, 4, 4, 4 },
    .{ 31, 1, 2, 4, 8, 16, 31 },
    .{ 14, 17, 19, 21, 25, 17, 14 }, // 0
    .{ 4, 12, 4, 4, 4, 4, 14 },
    .{ 14, 17, 1, 6, 8, 16, 31 },
    .{ 30, 1, 1, 14, 1, 1, 30 },
    .{ 18, 18, 18, 31, 2, 2, 2 },
    .{ 31, 16, 16, 30, 1, 1, 30 },
    .{ 14, 16, 30, 17, 17, 17, 14 },
    .{ 31, 1, 2, 4, 8, 8, 8 },
    .{ 14, 17, 17, 14, 17, 17, 14 },
    .{ 14, 17, 17, 15, 1, 1, 14 },
};

fn glyph(ch: u21) [7]u5 {
    return switch (ch) {
        'A'...'Z' => glyphs[ch - 'A'],
        'a'...'z' => glyphs[ch - 'a'],
        '0'...'9' => glyphs[26 + ch - '0'],
        '-' => .{ 0, 0, 0, 31, 0, 0, 0 },
        '.' => .{ 0, 0, 0, 0, 0, 12, 12 },
        '_' => .{ 0, 0, 0, 0, 0, 0, 31 },
        ':' => .{ 0, 4, 4, 0, 4, 4, 0 },
        else => @splat(0),
    };
}

/// Extrude block glyphs centered on the label grid in XY and resting at Z = 0.
pub fn text3d(gpa: Allocator, text: []const u8, height: f64, depth: f64, op_id: u32) Error!Mesh {
    if (std.mem.trim(u8, text, &std.ascii.whitespace).len == 0) return error.EmptyText;
    if (!finite(height) or !finite(depth) or height <= 1e-5 or depth <= 1e-5) return error.InvalidDimension;
    const utf8 = std.unicode.Utf8View.init(text) catch return error.InvalidUtf8;
    const count = std.unicode.utf8CountCodepoints(text) catch unreachable;
    if (count > 64) return error.TextTooLong;
    const cell = height / 7;
    const width = cell * (6 * float(count) - 1);
    if (!finite(width)) return error.InvalidDimension;
    const gap = cell * 0.04;
    var m: Mesh = .empty;
    errdefer m.deinit(gpa);
    const tag = try m.internTag(gpa, "text");
    var chars = utf8.iterator();
    var i: usize = 0;
    while (chars.nextCodepoint()) |ch| : (i += 1) {
        const x = (6 * float(i) - (6 * float(count) - 1) * 0.5) * cell;
        for (glyph(ch), 0..) |bits, row| {
            const cy = (3 - float(row)) * cell;
            var col: usize = 0;
            while (col < 5) {
                if ((bits >> @intCast(4 - col)) & 1 == 0) {
                    col += 1;
                    continue;
                }
                const start = col;
                while (col < 5 and (bits >> @intCast(4 - col)) & 1 != 0) : (col += 1) {}
                // Separate neighboring rows by a small gap so disconnected strokes never touch.
                const x0 = x + float(start) * cell + gap * 0.5;
                const x1 = x + float(col) * cell - gap * 0.5;
                const y0 = cy - (cell - gap) * 0.5;
                const y1 = cy + (cell - gap) * 0.5;
                const base: u32 = @intCast(m.verts.items.len);
                for ([_]f64{ 0, depth }) |z| {
                    for ([_]Point{ .{ x0, y0 }, .{ x1, y0 }, .{ x1, y1 }, .{ x0, y1 } }) |p|
                        _ = try m.addVert(gpa, .init(p[0], p[1], z));
                }
                for ([_][4]u32{ .{ 4, 5, 6, 7 }, .{ 0, 3, 2, 1 }, .{ 0, 1, 5, 4 }, .{ 2, 3, 7, 6 }, .{ 3, 0, 4, 7 }, .{ 1, 2, 6, 5 } }) |f|
                    _ = try m.addFace(gpa, &.{ base + f[0], base + f[1], base + f[2], base + f[3] }, op_id, tag);
            }
        }
    }
    if (m.faces.items.len == 0) return error.NoVisibleGlyphs;
    return m;
}

test "concave extrude2d preserves multiple hole boundaries and reversed elevations" {
    const gpa = std.testing.allocator;
    const outer: []const Point = &.{ .{ 0, 0 }, .{ 6, 0 }, .{ 6, 3 }, .{ 4, 3 }, .{ 4, 5 }, .{ 0, 5 } };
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
