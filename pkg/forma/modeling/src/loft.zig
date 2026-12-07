//! Loft between closed XY profiles, using phase-aligned perimeter samples.
const std = @import("std");
const mesh = @import("zigui_forma_mesh");
const ring_solid = @import("ring_solid.zig");
const Mesh = mesh.Mesh;
const Allocator = std.mem.Allocator;
const Point = [2]f64;

pub const Section = struct { z: f64, points: []const [2]f64 };
pub const Error = Mesh.Error || error{ InvalidSections, InvalidProfile };

/// Sections may be supplied in any order, but must have distinct finite elevations.
/// Each perimeter is sampled at `segs_in` (clamped to 8...128) equally spaced points.
/// The caller owns the returned mesh.
pub fn make(gpa: Allocator, sections: []const Section, segs_in: usize, op_id: u32) Error!Mesh {
    if (sections.len < 2) return error.InvalidSections;
    for (sections) |s| if (!std.math.isFinite(s.z)) return error.InvalidSections;
    const segs = std.math.clamp(segs_in, 8, 128);
    const ordered = try gpa.dupe(Section, sections);
    defer gpa.free(ordered);
    std.mem.sortUnstable(Section, ordered, {}, byHeight);
    for (ordered[1..], ordered[0 .. ordered.len - 1]) |hi, lo| {
        if (hi.z == lo.z) return error.InvalidSections;
    }

    var m: Mesh = .empty;
    errdefer m.deinit(gpa);
    try ring_solid.reserve(gpa, &m, sections.len, segs);
    var scratch: std.ArrayList(Point) = .empty;
    defer scratch.deinit(gpa);
    var sampled: [128]Point = undefined;
    for (ordered) |s| {
        const ring = sampled[0..segs];
        const start = try resample(gpa, &scratch, s.points, ring);
        for (0..segs) |i| {
            const p = ring[(start + i) % segs];
            _ = try m.addVert(gpa, .init(p[0], p[1], s.z));
        }
    }
    try ring_solid.close(gpa, &m, segs, op_id, "loft");
    return m;
}

fn byHeight(_: void, a: Section, b: Section) bool {
    return a.z < b.z;
}

fn same(a: Point, b: Point) bool {
    return a[0] == b[0] and a[1] == b[1];
}

fn cross(a: Point, b: Point, c: Point) f64 {
    return (b[0] - a[0]) * (c[1] - a[1]) - (b[1] - a[1]) * (c[0] - a[0]);
}

fn between(a: Point, b: Point, p: Point) bool {
    return @min(a[0], b[0]) <= p[0] and p[0] <= @max(a[0], b[0]) and
        @min(a[1], b[1]) <= p[1] and p[1] <= @max(a[1], b[1]);
}

fn opposite(a: f64, b: f64) bool {
    return (a < 0 and b > 0) or (a > 0 and b < 0);
}

fn intersects(a: Point, b: Point, c: Point, d: Point) bool {
    const abc = cross(a, b, c);
    const abd = cross(a, b, d);
    const cda = cross(c, d, a);
    const cdb = cross(c, d, b);
    return (opposite(abc, abd) and opposite(cda, cdb)) or
        (abc == 0 and between(a, b, c)) or (abd == 0 and between(a, b, d)) or
        (cda == 0 and between(c, d, a)) or (cdb == 0 and between(c, d, b));
}

fn simpleArea(points: []const Point) Error!f64 {
    if (points.len < 3) return error.InvalidProfile;
    var area: f64 = 0;
    // ponytail: pairwise edge checks; use a sweep line if large input profiles need it.
    for (points, 0..) |a, i| {
        const b = points[(i + 1) % points.len];
        const c = points[(i + 2) % points.len];
        if (same(a, b) or (cross(a, b, c) == 0 and (between(a, b, c) or between(b, c, a))))
            return error.InvalidProfile;
        area += cross(points[0], a, b);
        const end = if (i == 0) points.len - 1 else points.len;
        if (i + 2 >= end) continue;
        for (i + 2..end) |j| {
            if (intersects(a, b, points[j], points[(j + 1) % points.len])) return error.InvalidProfile;
        }
    }
    if (!std.math.isFinite(area) or area == 0) return error.InvalidProfile;
    return area;
}

fn edgeLength(a: Point, b: Point) f64 {
    return std.math.hypot(b[0] - a[0], b[1] - a[1]);
}

fn resample(gpa: Allocator, scratch: *std.ArrayList(Point), raw: []const Point, out: []Point) Error!usize {
    scratch.clearRetainingCapacity();
    for (raw) |p| {
        if (!std.math.isFinite(p[0]) or !std.math.isFinite(p[1])) return error.InvalidProfile;
        if (scratch.items.len == 0 or !same(scratch.items[scratch.items.len - 1], p)) try scratch.append(gpa, p);
    }
    var points = scratch.items;
    if (points.len > 1 and same(points[0], points[points.len - 1])) points = points[0 .. points.len - 1];
    if (try simpleArea(points) < 0) std.mem.reverse(Point, points);

    var total: f64 = 0;
    for (points, 0..) |p, i| total += edgeLength(p, points[(i + 1) % points.len]);
    if (!std.math.isFinite(total) or total < 1e-9) return error.InvalidProfile;
    var edge: usize = 0;
    var prev: f64 = 0;
    var next = edgeLength(points[0], points[1]);
    const n: f64 = @floatFromInt(out.len);
    var cx: f64 = 0;
    var cy: f64 = 0;
    for (out, 0..) |*p, k| {
        const target = total * (@as(f64, @floatFromInt(k)) / n);
        while (edge + 1 < points.len and next < target) {
            edge += 1;
            prev = next;
            next += edgeLength(points[edge], points[(edge + 1) % points.len]);
        }
        const a = points[edge];
        const b = points[(edge + 1) % points.len];
        const t = if (next > prev) (target - prev) / (next - prev) else 0;
        p.* = .{ a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t };
        cx += (p[0] - points[0][0]) / n;
        cy += (p[1] - points[0][1]) / n;
    }
    // A coarse sample can bridge a concavity and cross another edge.
    if (try simpleArea(out) < 0) return error.InvalidProfile;
    var start: usize = 0;
    var best = std.math.inf(f64);
    for (out, 0..) |p, i| {
        const angle = @abs(std.math.atan2(p[1] - points[0][1] - cy, p[0] - points[0][0] - cx));
        if (angle < best) {
            best = angle;
            start = i;
        }
    }
    return start;
}

test "loft preserves a concave notch with reversed winding and uneven section order" {
    const t = std.testing;
    const gpa = t.allocator;
    const ccw = [_]Point{ .{ 0, 0 }, .{ 2, 0 }, .{ 2, 1 }, .{ 1, 1 }, .{ 1, 2 }, .{ 0, 2 } };
    const cw = [_]Point{ .{ 0, 0 }, .{ 0, 2 }, .{ 1, 2 }, .{ 1, 1 }, .{ 2, 1 }, .{ 2, 0 }, .{ 2, 0 }, .{ 0, 0 } };
    var m = try make(gpa, &.{ .{ .z = 3, .points = &cw }, .{ .z = -1, .points = &ccw }, .{ .z = 0, .points = &ccw } }, 16, 17);
    defer m.deinit(gpa);
    var inv = try mesh.Invariants.compute(gpa, &m);
    defer inv.deinit(gpa);
    try t.expect(inv.isValidSolid());
    try t.expectEqual(@as(usize, 0), inv.degenerate_faces);
    try t.expectApproxEqAbs(@as(f64, 12), inv.signed_volume, 1e-12);
}

test "loft resamples profiles with different vertex counts" {
    const t = std.testing;
    const gpa = t.allocator;
    const tri = [_]Point{ .{ -2, -1 }, .{ 2, -1 }, .{ 0, 2 } };
    const quad = [_]Point{ .{ -1, -1 }, .{ 1, -1 }, .{ 1, 1 }, .{ -1, 1 } };
    var m = try make(gpa, &.{ .{ .z = 0, .points = &tri }, .{ .z = 1, .points = &quad } }, 23, 2);
    defer m.deinit(gpa);
    var inv = try mesh.Invariants.compute(gpa, &m);
    defer inv.deinit(gpa);
    try t.expect(inv.isValidSolid());
    try t.expect(inv.signed_volume > 0);
}

test "loft rejects crossed profiles and coincident sections" {
    const t = std.testing;
    const gpa = t.allocator;
    const square = [_]Point{ .{ 0, 0 }, .{ 2, 0 }, .{ 2, 2 }, .{ 0, 2 } };
    // Nonzero signed area, so the crossing needs an edge test.
    const crossed = [_]Point{ .{ 0, 0 }, .{ 2, 2 }, .{ 0, 2 }, .{ 3, 0 } };
    try t.expectError(error.InvalidProfile, make(gpa, &.{ .{ .z = 0, .points = &crossed }, .{ .z = 1, .points = &square } }, 16, 0));
    try t.expectError(error.InvalidSections, make(gpa, &.{ .{ .z = 1, .points = &square }, .{ .z = 1, .points = &square } }, 16, 0));
}
