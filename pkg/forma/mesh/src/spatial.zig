//! Horizontal sections and solid clearance for finite, consistently wound closed meshes.

const std = @import("std");
const math = @import("math.zig");
const Mesh = @import("Mesh.zig");
const Triangulator = @import("Triangulator.zig");
const Allocator = std.mem.Allocator;
const Vec3 = math.Vec3;
const query = @import("spatial_query.zig");
const Budget = query.Budget;
const solids = @import("spatial_clearance.zig");

/// Geometry, resource limit and scratch allocation failures.
pub const Error = query.Error;
/// Surface distance or collision report for a pair of solids.
pub const Clearance = solids.Clearance;
/// Euclidean clearance, including shell containment and cavities.
pub const clearance = solids.clearance;

/// Bounds and metrics for the nonempty loops of a horizontal cut.
pub const Section = struct {
    loops: usize = 0,
    area: f64 = 0,
    perimeter: f64 = 0,
    min: [2]f64 = @splat(0),
    max: [2]f64 = @splat(0),
};

const no_edge = std.math.maxInt(u64);

fn edgeKey(a: u32, b: u32) u64 {
    return (@as(u64, @min(a, b)) << 32) | @max(a, b);
}

fn cutPoint(verts: []const Vec3, key: u64, z: f64) [2]f64 {
    const a = verts[@intCast(key >> 32)];
    const b = verts[@as(u32, @truncate(key))];
    const p = if (a.z == z) a else if (b.z == z) b else a.lerp(b, (z - a.z) / (b.z - a.z));
    return .{ p.x, p.y };
}

/// Slice using the limit from below: Z == z is on the upper side of the cut.
/// Tangencies without area and out-of-range sections have zero bounds and metrics.
pub fn section(gpa: Allocator, mesh: *const Mesh, z: f64) Error!Section {
    if (!std.math.isFinite(z)) return error.InvalidGeometry;
    try query.validate(mesh);
    const verts = mesh.verts.items;
    var budget: Budget = .{};
    var tri: Triangulator = .empty;
    defer tri.deinit(gpa);
    var next: std.AutoHashMapUnmanaged(u64, u64) = .empty;
    defer next.deinit(gpa);

    for (mesh.faces.items, 0..) |_, fi| {
        const corners = mesh.faceCorners(fi);
        if (corners.len < 3) return error.InvalidGeometry;
        const first_above = verts[corners[0]].z >= z;
        const crosses = for (corners[1..]) |vi| {
            if ((verts[vi].z >= z) != first_above) break true;
        } else false;
        if (!crosses) continue;
        for (try query.faceTris(gpa, mesh, fi, &tri, &budget)) |ids| {
            var from: u64 = no_edge;
            var to: u64 = no_edge;
            for (ids, 0..) |a, i| {
                const b = ids[(i + 1) % 3];
                const above = verts[a].z >= z;
                if (above == (verts[b].z >= z)) continue;
                // Directed segments follow the winding, with solid on the left.
                if (above) from = edgeKey(a, b) else to = edgeKey(a, b);
            }
            if (from == no_edge) continue;
            // Track cut edges, not rounded XY positions. Zero-length segments at
            // coincident endpoints preserve the topology of an exact vertex cut.
            const entry = try next.getOrPut(gpa, from);
            if (entry.found_existing) return error.InvalidGeometry;
            entry.value_ptr.* = to;
        }
    }

    var out: Section = .{};
    var edges = next.iterator();
    while (edges.next()) |entry| {
        if (entry.value_ptr.* == no_edge) continue;
        const start = entry.key_ptr.*;
        const origin = cutPoint(verts, start, z);
        var a = origin;
        var current = start;
        var area2: f64 = 0;
        var perimeter: f64 = 0;
        var lo = origin;
        var hi = origin;
        while (true) {
            const link = next.getPtr(current) orelse return error.InvalidGeometry;
            if (link.* == no_edge) return error.InvalidGeometry;
            current = link.*;
            link.* = no_edge;
            const b = cutPoint(verts, current, z);
            // Translate before shoelace to avoid cancellation for remote parts.
            area2 += (a[0] - origin[0]) * (b[1] - origin[1]) -
                (a[1] - origin[1]) * (b[0] - origin[0]);
            perimeter += std.math.hypot(b[0] - a[0], b[1] - a[1]);
            for (0..2) |k| {
                lo[k] = @min(lo[k], b[k]);
                hi[k] = @max(hi[k], b[k]);
            }
            if (current == start) break;
            a = b;
        }
        if (area2 == 0) continue;
        for (0..2) |k| {
            out.min[k] = if (out.loops == 0) lo[k] else @min(out.min[k], lo[k]);
            out.max[k] = if (out.loops == 0) hi[k] else @max(out.max[k], hi[k]);
        }
        out.loops += 1;
        out.area += area2 * 0.5;
        out.perimeter += perimeter;
    }
    out.area = @abs(out.area);
    if (!std.math.isFinite(out.area) or !std.math.isFinite(out.perimeter))
        return error.InvalidGeometry;
    return out;
}

const fixtures = @import("fixtures.zig");
const testing = std.testing;

fn expectSection(s: Section, loops: usize, area: f64, perimeter: f64) !void {
    try testing.expectEqual(loops, s.loops);
    try testing.expectApproxEqAbs(area, s.area, 1e-10);
    try testing.expectApproxEqAbs(perimeter, s.perimeter, 1e-10);
}

fn expectClearance(c: Clearance, collision: bool, distance: f64) !void {
    try testing.expectEqual(collision, c.collision);
    try testing.expectApproxEqAbs(distance, c.distance, 1e-10);
}

fn expectPoint(want: Vec3, got: ?Vec3) !void {
    const point = got orelse return error.TestUnexpectedResult;
    for (want.toArray(), point.toArray()) |w, p| try testing.expectApproxEqAbs(w, p, 1e-10);
}

test "section follows the half-open elevation convention and subtracts cavity loops" {
    const gpa = testing.allocator;
    var m = try fixtures.box(gpa, .init(6, 4, 4));
    defer m.deinit(gpa);
    var cavity = try fixtures.box(gpa, .init(4, 2, 2));
    defer cavity.deinit(gpa);
    cavity.flipWinding();
    try m.appendMesh(gpa, &cavity);
    try fixtures.addBox(&m, gpa, .init(5, -1, -2), .init(6, 1, 2), "island");
    m.translate(.init(1e9, -1e9, 0));

    const s = try section(gpa, &m, 0);
    try expectSection(s, 3, 18, 38);
    try testing.expectEqual([2]f64{ 1e9 - 3, -1e9 - 2 }, s.min);
    try testing.expectEqual([2]f64{ 1e9 + 6, -1e9 + 2 }, s.max);
    try expectSection(try section(gpa, &m, 2), 2, 26, 26);
    try testing.expectEqual(Section{}, try section(gpa, &m, -2));
    try testing.expectEqual(Section{}, try section(gpa, &m, 3));
}

test "section remains connected through exact vertex and edge elevations" {
    const gpa = testing.allocator;
    var m = try fixtures.box(gpa, .init(2, 2, 2));
    defer m.deinit(gpa);
    for (m.verts.items) |*p| p.z += p.x;
    // The cut passes through two original edges but creates just one rectangle.
    try expectSection(try section(gpa, &m, 0), 1, 4, 8);
    // At the highest elevation only an edge touches the cut.
    try testing.expectEqual(Section{}, try section(gpa, &m, 2));
}

test "clearance handles diagonal distances, coplanar contact and transverse penetration" {
    const gpa = testing.allocator;
    var a = try fixtures.box(gpa, .init(2, 2, 2));
    defer a.deinit(gpa);
    var b = try fixtures.box(gpa, .init(2, 2, 2));
    defer b.deinit(gpa);
    b.translate(.init(3, 3, 4));
    try expectClearance(try clearance(gpa, &a, &b), false, @sqrt(@as(f64, 6)));
    b.translate(.init(-2.5, -2.5, -2));
    try expectClearance(try clearance(gpa, &a, &b), true, 0);
    b.translate(.init(0, 0, 0.000001));
    const near = try clearance(gpa, &a, &b);
    try expectClearance(near, true, 0);
    try expectPoint(.init(-1.5, -1.5, 0.000001), near.aabb_gap);
    try testing.expect(near.closest_a == null and near.closest_b == null);
    var c = try fixtures.box(gpa, .init(6, 0.5, 0.5));
    defer c.deinit(gpa);
    c.rotateDeg(0, 0, 25);
    try expectClearance(try clearance(gpa, &a, &c), true, 0);
}

test "clearance reports the interior of both edges for skew solids" {
    const gpa = testing.allocator;
    var a = try fixtures.box(gpa, .init(4, 1, 1));
    defer a.deinit(gpa);
    var b = try fixtures.box(gpa, .init(1, 4, 1));
    defer b.deinit(gpa);
    for (a.verts.items) |*p| p.z += p.y;
    for (b.verts.items) |*p| p.z += p.x;
    b.translate(.init(0, 0, 3));

    // The unique vertical unit gap joins A's top edge and B's bottom edge.
    const forward = try clearance(gpa, &a, &b);
    try expectClearance(forward, false, 1);
    try expectPoint(.init(-0.5, 0.5, 1), forward.closest_a);
    try expectPoint(.init(-0.5, 0.5, 2), forward.closest_b);
    const reverse = try clearance(gpa, &b, &a);
    try expectClearance(reverse, false, 1);
    try expectPoint(.init(-0.5, 0.5, 2), reverse.closest_a);
    try expectPoint(.init(-0.5, 0.5, 1), reverse.closest_b);
}

test "clearance reports a vertex projected into the interior of a face" {
    const gpa = testing.allocator;
    var a = try fixtures.box(gpa, .init(2, 2, 2));
    defer a.deinit(gpa);
    var b = try fixtures.box(gpa, .init(1, 1, 1));
    defer b.deinit(gpa);
    for (b.verts.items) |*p| p.z += p.x + p.y;
    b.translate(.init(0.25, 0.125, 4));

    const result = try clearance(gpa, &a, &b);
    try expectClearance(result, false, 1.5);
    try expectPoint(.init(-0.25, -0.375, 1), result.closest_a);
    try expectPoint(.init(-0.25, -0.375, 2.5), result.closest_b);
}

test "clearance checks every component and respects inward cavity winding" {
    const gpa = testing.allocator;
    var outer = try fixtures.box(gpa, .init(10, 10, 10));
    defer outer.deinit(gpa);
    var inner = try fixtures.box(gpa, .init(2, 2, 2));
    defer inner.deinit(gpa);
    var cavity = try fixtures.box(gpa, .init(6, 6, 6));
    defer cavity.deinit(gpa);
    const inside = try clearance(gpa, &outer, &inner);
    try expectClearance(inside, true, 0);
    try expectPoint(.splat(-6), inside.aabb_gap);
    cavity.flipWinding();
    try outer.appendMesh(gpa, &cavity);
    try expectClearance(try clearance(gpa, &inner, &outer), false, 2);
    try expectClearance(try clearance(gpa, &outer, &inner), false, 2);

    var islands: Mesh = .empty;
    defer islands.deinit(gpa);
    try fixtures.addBox(&islands, gpa, .init(10, 10, 10), .init(11, 11, 11), "first");
    inner.translate(.init(4, 0, 0));
    inner.scaleBy(.splat(0.9));
    inner.translate(.init(0.4, 0, 0));
    try islands.appendMesh(gpa, &inner);
    try expectClearance(try clearance(gpa, &islands, &outer), true, 0);
    const empty = try clearance(gpa, &outer, &Mesh.empty);
    try testing.expectEqual(Clearance{ .distance = std.math.inf(f64), .collision = false }, empty);
}

fn exerciseSpatialAllocations(gpa: Allocator) !void {
    var a = try fixtures.box(gpa, .init(4, 4, 4));
    defer a.deinit(gpa);
    var b = try fixtures.box(gpa, .init(2, 2, 2));
    defer b.deinit(gpa);
    _ = try section(gpa, &a, 0);
    _ = try clearance(gpa, &a, &b);
}

test "spatial queries release scratch storage on allocation failure" {
    try testing.checkAllAllocationFailures(testing.allocator, exerciseSpatialAllocations, .{});
}
