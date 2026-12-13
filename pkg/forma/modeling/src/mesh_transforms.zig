//! Nonlinear mesh deformations and half-space trimming. Returned meshes belong to the caller.

const std = @import("std");
const geom = @import("zigui_forma_mesh");
const boolean = @import("boolean.zig");
const Allocator = std.mem.Allocator;
const Mesh = geom.Mesh;
const Vec3 = geom.Vec3;
const rebuild = @import("mesh_rebuild.zig");
const subdivide = @import("mesh_subdivide.zig").subdivide;

/// Geometry, topology and allocation failures.
pub const Error = boolean.Error;
/// Source axis used for bending or mapping to a curve.
pub const Axis = @import("placement.zig").Axis;
/// Bounds-relative deformation modes.
pub const SimpleMode = enum { bend, twist, taper };
/// Maximum number of input path points, including duplicates.
pub const max_curve_points = 256;
/// Trim an open surface or a solid against a plane.
pub const bisect = @import("mesh_bisect.zig").bisect;
/// Reconstruct a mesh on a voxel grid.
pub const remeshVoxel = @import("mesh_voxel.zig").remeshVoxel;

fn component(p: Vec3, axis: Axis) f64 {
    return p.toArray()[@backingInt(axis)];
}

fn basis(axis: Axis) Vec3 {
    return switch (axis) {
        .x => .unit_x,
        .y => .unit_y,
        .z => .unit_z,
    };
}

fn fraction(v: f64, span: f64) f64 {
    return if (span > 0) std.math.clamp(v / span, 0, 1) else 0;
}

fn finishDeform(out: *Mesh) Error!void {
    const bb = try rebuild.bounds(out);
    const origin = rebuild.centered(bb);
    const p = out.verts.items;
    var vol6: f64 = 0;
    for (0..out.faces.items.len) |fi| {
        const a, const b, const c = out.faceCorners(fi)[0..3].*;
        const ab = p[b].sub(p[a]);
        const ac = p[c].sub(p[a]);
        const area = ab.cross(ac);
        const scale_sq = @max(ab.lenSq(), ac.lenSq());
        if (area.len() <= scale_sq * 1e-12) return error.InvalidGeometry;
        vol6 += p[a].sub(origin).dot(area);
    }
    if (!std.math.isFinite(vol6)) return error.InvalidGeometry;
    if (vol6 < 0) out.flipWinding();
}

/// Bounds-relative bend, twist or taper. Zero subdivisions selects an automatic density.
pub fn deformSimple(
    gpa: Allocator,
    mesh: *const Mesh,
    mode: SimpleMode,
    axis: Axis,
    angle_deg: f64,
    factor: f64,
    subdivs: usize,
    op_id: u32,
) Error!Mesh {
    if (!std.math.isFinite(angle_deg) or !std.math.isFinite(factor)) return error.InvalidGeometry;
    const bb = try rebuild.bounds(mesh);
    const center = rebuild.centered(bb);
    const span = component(bb.size(), axis);
    const steps: f64 = if (subdivs != 0)
        @floatFromInt(std.math.clamp(subdivs, 2, 24))
    else switch (mode) {
        .taper => 8,
        .bend, .twist => std.math.clamp(@ceil(@abs(angle_deg) / 12), 8, 24),
    };
    var out = try subdivide(gpa, mesh, @max(span / steps, 1e-4), op_id);
    errdefer out.deinit(gpa);
    const along = basis(axis);
    const inward: Vec3 = if (axis == .z) .unit_x else .unit_z;
    const angle = geom.math.degToRad(angle_deg);
    const taper = std.math.clamp(factor, -0.95, 4);
    for (out.verts.items) |*p| {
        const rel = p.sub(center);
        const t = rel.dot(along);
        const u = fraction(component(p.sub(bb.min), axis), span);
        p.* = switch (mode) {
            .twist => center.add(switch (axis) {
                .x => rel.rotateX((u - 0.5) * angle),
                .y => rel.rotateY((u - 0.5) * angle),
                .z => rel.rotateZ((u - 0.5) * angle),
            }),
            .taper => p.add(rel.sub(along.scale(t)).scale(u * taper)),
            .bend => blk: {
                if (span == 0 or @abs(angle) <= 1e-5) break :blk p.*;
                const r = span / angle;
                const theta = t / r;
                const h = rel.dot(inward);
                const s = @sin(theta / 2);
                break :blk p.add(along.scale((r - h) * @sin(theta) - t))
                    .add(inward.scale(2 * (r - h) * s * s));
            },
        };
    }
    try finishDeform(&out);
    return out;
}

const Frame = struct {
    p: Vec3,
    s: f64,
    n: Vec3 = .zero,
    b: Vec3 = .zero,
};

/// Map the source axis to arc length and carry the cross section in a parallel-transport frame.
pub fn deformCurve(
    gpa: Allocator,
    mesh: *const Mesh,
    path: []const Vec3,
    axis: Axis,
    op_id: u32,
) Error!Mesh {
    const bb = try rebuild.bounds(mesh);
    if (path.len < 2 or path.len > max_curve_points) return error.InvalidGeometry;
    var buf: [max_curve_points]Frame = undefined;
    var count: usize = 0;
    for (path) |p| {
        if (!p.isFinite()) return error.InvalidGeometry;
        const prev = if (count > 0) buf[count - 1] else Frame{ .p = p, .s = 0 };
        const length = p.sub(prev.p).len();
        if (count > 0 and length <= 1e-15) continue;
        const s = prev.s + length;
        if (!std.math.isFinite(s)) return error.InvalidGeometry;
        if (count > 0 and s <= prev.s) continue;
        buf[count] = .{ .p = p, .s = s };
        count += 1;
    }
    if (count < 2) return error.InvalidGeometry;
    const frames = buf[0..count];
    var prev_t = frames[1].p.sub(frames[0].p).normalized();
    var n = prev_t.cross(if (@abs(prev_t.z) < 0.9) Vec3.unit_z else Vec3.unit_y).normalized();
    frames[0].n = n;
    frames[0].b = prev_t.cross(n);
    for (1..count) |i| {
        const t = frames[@min(i + 1, count - 1)].p.sub(frames[i - 1].p).normalized();
        const cross = prev_t.cross(t);
        const cosine = prev_t.dot(t);
        if (t.lenSq() == 0 or cosine <= -1 + 1e-12) return error.InvalidGeometry;
        // Shortest rotation from prev_t to t (Rodrigues, with cross carrying sin(theta)).
        n = n.add(cross.cross(n)).add(cross.cross(cross.cross(n)).div(1 + cosine)).normalized();
        frames[i].n = n;
        frames[i].b = t.cross(n).normalized();
        prev_t = t;
    }
    const span = component(bb.size(), axis);
    const steps: f64 = @floatFromInt(std.math.clamp(count, 8, 24));
    var out = try subdivide(gpa, mesh, @max(span / steps, 1e-4), op_id);
    errdefer out.deinit(gpa);
    const center = rebuild.centered(bb);
    const length = frames[count - 1].s;
    for (out.verts.items) |*p| {
        const s = fraction(component(p.sub(bb.min), axis), span) * length;
        var lo: usize = 0;
        var hi = count - 1;
        while (hi - lo > 1) {
            const mid = (lo + hi) / 2;
            if (frames[mid].s < s) lo = mid else hi = mid;
        }
        const a, const b = .{ frames[lo], frames[hi] };
        const u = fraction(s - a.s, b.s - a.s);
        const rel = p.sub(center);
        const x = if (axis == .x) rel.y else rel.x;
        const y = if (axis == .z) rel.y else rel.z;
        p.* = a.p.lerp(b.p, u)
            .add(a.n.lerp(b.n, u).normalized().scale(x))
            .add(a.b.lerp(b.b, u).normalized().scale(y));
    }
    try finishDeform(&out);
    return out;
}

/// Trilinear bounds-to-cage map. Corner order is [000, 100, 010, 110, 001, 101, 011, 111].
pub fn deformLattice(gpa: Allocator, mesh: *const Mesh, cage: [8]Vec3, op_id: u32) Error!Mesh {
    const bb = try rebuild.bounds(mesh);
    for (cage) |p| if (!p.isFinite()) return error.InvalidGeometry;
    const span = bb.size();
    var out = try subdivide(gpa, mesh, @max(span.z / 6, 1e-4), op_id);
    errdefer out.deinit(gpa);
    for (out.verts.items) |*p| {
        const d = p.sub(bb.min);
        const x = fraction(d.x, span.x);
        const y = fraction(d.y, span.y);
        const z = fraction(d.z, span.z);
        const bottom = cage[0].lerp(cage[1], x).lerp(cage[2].lerp(cage[3], x), y);
        const top = cage[4].lerp(cage[5], x).lerp(cage[6].lerp(cage[7], x), y);
        p.* = bottom.lerp(top, z);
    }
    try finishDeform(&out);
    return out;
}

const testing = std.testing;
const primitives = @import("primitives.zig");

fn expectSolid(mesh: *const Mesh) !f64 {
    var inv = try geom.Invariants.compute(testing.allocator, mesh);
    defer inv.deinit(testing.allocator);
    try testing.expect(inv.watertight and inv.consistent_winding and inv.degenerate_faces == 0);
    return inv.signed_volume;
}

test "simple deformations curve, rotate and taper without creating seams" {
    const gpa = testing.allocator;
    var source = try primitives.box(gpa, 2, 1, 4, 1);
    defer source.deinit(gpa);
    var mat = geom.Material.default;
    mat.name = "rim";
    mat.color = .{ 1, 0, 0, 1 };
    try source.assignMaterial(gpa, mat, "top");
    try source.ensureUvs(gpa);
    source.corner_uvs.items[0..4].* = .{ .{ 0, 0 }, .{ 1, 0 }, .{ 1, 1 }, .{ 0, 1 } };
    var taper = try deformSimple(gpa, &source, .taper, .z, 45, -0.5, 0, 2);
    defer taper.deinit(gpa);
    try testing.expectApproxEqAbs(@as(f64, 0.5), taper.verts.items[5].x, 1e-12);
    try testing.expectApproxEqAbs(@as(f64, 14.0 / 3.0), try expectSolid(&taper), 1e-10);
    for (taper.faces.items, 0..) |f, fi| {
        if (f.hasTag(taper.findTag("top").?)) {
            try testing.expectEqualStrings("rim", taper.materials.items[f.mat_id].name);
            for (taper.faceCorners(fi), rebuild.faceUvs(&taper, f).?) |id, uv| {
                const p = taper.verts.items[id];
                try testing.expectApproxEqAbs(p.x + 0.5, @as(f64, uv.?[0]), 1e-7);
                try testing.expectApproxEqAbs(p.y * 2 + 0.5, @as(f64, uv.?[1]), 1e-7);
            }
        }
        try testing.expectEqual(@as(u32, 2), f.op_id);
    }
    var twist = try deformSimple(gpa, &source, .twist, .z, 90, 0, 0, 2);
    defer twist.deinit(gpa);
    try testing.expectApproxEqAbs(@as(f64, 0.5 / @sqrt(2.0)), twist.verts.items[5].y, 1e-12);
    try testing.expectApproxEqAbs(@as(f64, 8), try expectSolid(&twist), 0.2);
    var bend = try deformSimple(gpa, &source, .bend, .z, 90, 0, 0, 2);
    defer bend.deinit(gpa);
    try testing.expect(bend.aabb().max.x > 1.3);
    try testing.expect(try expectSolid(&bend) > 0);
}

test "curve follows arc length; lattice uses bit-ordered corners" {
    const gpa = testing.allocator;
    var rod = try primitives.box(gpa, 4, 0.2, 0.3, 1);
    defer rod.deinit(gpa);
    const path = [_]Vec3{ .zero, .init(1, 0, 0), .init(1, 0, 0), .init(1, 3, 0) };
    var curve = try deformCurve(gpa, &rod, &path, .x, 2);
    defer curve.deinit(gpa);
    try testing.expectApproxEqAbs(@as(f64, 3), curve.aabb().max.y, 1e-12);
    // The middle of the rod is halfway down the path, not at the middle control point (1,0,0).
    var found_middle = false;
    for (curve.verts.items) |p| if (@abs(p.x - 1) < 1e-12 and @abs(p.y - 1) < 1e-12) {
        found_middle = true;
        break;
    };
    try testing.expect(found_middle);
    try testing.expect(try expectSolid(&curve) > 0);
    try testing.expectError(
        error.InvalidGeometry,
        deformCurve(gpa, &rod, &.{ .zero, .zero }, .x, 2),
    );

    var lattice = try deformLattice(gpa, &rod, .{
        .init(-1, -1, -1), .init(1, -1, -1), .init(-1, 1, -1), .init(1, 1, -1),
        .init(0, 0, 1),    .init(1, 0, 1),   .init(0, 1, 1),   .init(1, 1, 1),
    }, 3);
    defer lattice.deinit(gpa);
    try testing.expect(Vec3.init(0, 1, 1).eql(lattice.verts.items[7]));
    try testing.expectApproxEqAbs(@as(f64, 14.0 / 3.0), try expectSolid(&lattice), 1e-10);
}

test "lattice fails when the cage collapses the mesh to a point" {
    const gpa = testing.allocator;
    var box = try primitives.box(gpa, 2, 2, 2, 1);
    defer box.deinit(gpa);
    try testing.expectError(error.InvalidGeometry, deformLattice(gpa, &box, @splat(.zero), 2));
}

test "bisect keeps either half, caps outward or leaves an open planar rim" {
    const gpa = testing.allocator;
    var source = try primitives.box(gpa, 2, 2, 2, 1);
    defer source.deinit(gpa);
    source.translate(.init(30, -12, 0));
    for ([_]bool{ false, true }) |clear_inner| {
        var solid = try bisect(gpa, &source, .init(0, 0, 2), 0.25, clear_inner, true, 2);
        defer solid.deinit(gpa);
        const volume: f64 = if (clear_inner) 3 else 5;
        try testing.expectApproxEqAbs(volume, try expectSolid(&solid), 1e-10);
        const tag = solid.findTag("bisect_cap").?;
        for (solid.faces.items, 0..) |face, fi| {
            if (!face.hasTag(tag)) continue;
            const normal_z: f64 = if (clear_inner) -1 else 1;
            try testing.expectApproxEqAbs(normal_z, solid.faceNormal(fi).z, 1e-12);
            for (solid.faceCorners(fi)) |id|
                try testing.expectApproxEqAbs(@as(f64, 0.25), solid.verts.items[id].z, 1e-12);
        }
    }
    var open = try bisect(gpa, &source, .unit_z, 0.25, false, false, 2);
    defer open.deinit(gpa);
    var inv = try geom.Invariants.compute(gpa, &open);
    defer inv.deinit(gpa);
    try testing.expect(inv.boundary_edges > 0 and inv.non_manifold_edges == 0);
    try testing.expect(open.findTag("bisect_cap") == null);
    try testing.expectApproxEqAbs(@as(f64, 0.25), open.aabb().max.z, 1e-12);
}

test "capped bisect preserves the bore of an annular solid" {
    const gpa = testing.allocator;
    var ring = try primitives.pipe(gpa, 2, 1, 2, 16, 1);
    defer ring.deinit(gpa);
    var half = try bisect(gpa, &ring, .init(0.2, -0.1, 1), 0, false, true, 2);
    defer half.deinit(gpa);
    var inv = try geom.Invariants.compute(gpa, &half);
    defer inv.deinit(gpa);
    try testing.expect(inv.isValidSolid());
    try testing.expectEqual(@as(i64, 1), inv.genus);
    try testing.expectApproxEqAbs(24 * @sin(std.math.pi / 8.0), inv.signed_volume, 1e-8);
    const n = Vec3.init(0.2, -0.1, 1).normalized();
    const cap = half.findTag("bisect_cap").?;
    for (half.faces.items, 0..) |face, fi| {
        if (!face.hasTag(cap)) continue;
        try testing.expectApproxEqAbs(@as(f64, 1), half.faceNormal(fi).dot(n), 1e-8);
        for (half.faceCorners(fi)) |id|
            try testing.expect(@abs(half.verts.items[id].dot(n)) < 1e-8);
    }
}
