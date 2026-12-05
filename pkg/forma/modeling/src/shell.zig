//! Hollow a convex solid by moving each supporting face inward by the wall thickness.
const std = @import("std");
const fm = @import("zigui_forma_mesh");
const boolean = @import("boolean.zig");
const hull = @import("shell_hull.zig");
const Allocator = std.mem.Allocator;
const Mesh = fm.Mesh;

pub const Error = hull.Error || boolean.Error || error{ InvalidThickness, NoTopFace };

/// `open_top` removes the roof at maximum Z; a pointed top has no roof to remove.
/// The returned mesh is owned by the caller. The input must be a single convex solid.
pub fn apply(
    gpa: Allocator,
    mesh: *const Mesh,
    thickness: f64,
    open_top: bool,
    op_id: u32,
) Error!Mesh {
    if (!std.math.isFinite(thickness) or thickness <= 0) return error.InvalidThickness;
    const shape = try hull.Shape.init(gpa, mesh);
    defer gpa.free(shape.planes);
    if (thickness <= 4 * shape.eps) return error.ImpossibleOffset;

    const bb = mesh.aabb();
    const top = bb.max.z - shape.origin.z;
    const roof = hull.Plane{ .normal = .unit_z, .distance = top };
    if (open_top) {
        for (shape.planes) |plane| {
            if (sameRoof(plane, roof, shape.eps)) break;
        } else return error.NoTopFace;
    }
    var cavity = try hull.Hull.init(gpa, mesh, shape.origin);
    defer cavity.deinit(gpa);
    for (shape.planes) |plane| {
        if (open_top and sameRoof(plane, roof, shape.eps)) continue;
        _ = try cavity.clip(gpa, .{
            .normal = plane.normal,
            .distance = plane.distance - thickness,
        }, shape.eps);
    }
    var inner = try cavity.emit(gpa, mesh, shape.origin, "cavity", false, op_id);
    defer inner.deinit(gpa);
    try hull.checkResult(gpa, &inner, shape.volume, 1);

    if (open_top) {
        try extendTop(gpa, &inner, bb.max.z, thickness, shape.eps, op_id);
        var out = try boolean.apply(gpa, mesh, &inner, .cut, op_id);
        errdefer out.deinit(gpa);
        try hull.checkResult(gpa, &out, shape.volume, 1);
        return out;
    }

    // A contained void is a distinct inward-facing component, not a second positive solid.
    inner.flipWinding();
    var out = try mesh.clone(gpa);
    errdefer out.deinit(gpa);
    try out.appendMesh(gpa, &inner);
    try hull.checkResult(gpa, &out, shape.volume, 2);
    return out;
}

fn sameRoof(plane: hull.Plane, roof: hull.Plane, eps: f64) bool {
    return plane.normal.sub(roof.normal).len() <= 1e-12 and
        @abs(plane.distance - roof.distance) <= eps;
}

/// Extend just the flat cap to make the Boolean cut transverse to the roof. The offset
/// geometry below the roof (including sloped walls and existing bevels) stays unchanged.
fn extendTop(
    gpa: Allocator,
    inner: *Mesh,
    top: f64,
    extension: f64,
    eps: f64,
    op_id: u32,
) hull.Error!void {
    const missing = std.math.maxInt(u32);
    const lifted = try gpa.alloc(u32, inner.verts.items.len);
    defer gpa.free(lifted);
    @memset(lifted, missing);
    var rim: std.AutoHashMapUnmanaged(u64, [2]u32) = .empty;
    defer rim.deinit(gpa);
    for (inner.faces.items, 0..) |face, fi| {
        const vs = inner.faceCorners(fi);
        for (vs) |i| {
            if (@abs(inner.verts.items[i].z - top) > eps) break;
        } else {
            const first = vs[0];
            for (vs, 0..) |a, i| {
                const b = if (i + 1 < vs.len) vs[i + 1] else first;
                const key = hull.edgeKey(a, b);
                if (!rim.remove(key)) try rim.put(gpa, key, .{ a, b });
                if (lifted[a] == missing) {
                    var p = inner.verts.items[a];
                    p.z = top + extension;
                    lifted[a] = try inner.addVert(gpa, p);
                }
                inner.corners.items[face.start + i] = lifted[a];
            }
        }
    }
    if (rim.count() < 3) return error.ImpossibleOffset;
    const tag = inner.findTag("cavity");
    var it = rim.valueIterator();
    while (it.next()) |edge| {
        const a, const b = edge.*;
        _ = try inner.addFace(gpa, &.{ a, b, lifted[b], lifted[a] }, op_id, tag);
    }
}

const primitives = @import("primitives.zig");
const bevel = @import("bevel.zig");
const testing = std.testing;

test "closed box cavity subtracts signed volume and retains outer bounds" {
    const gpa = testing.allocator;
    var box = try primitives.box(gpa, 4, 3, 2, 1);
    defer box.deinit(gpa);
    var result = try apply(gpa, &box, 0.25, false, 2);
    defer result.deinit(gpa);
    var inv = try fm.Invariants.compute(gpa, &result);
    defer inv.deinit(gpa);
    try testing.expect(inv.isValidSolid());
    try testing.expectEqual(@as(usize, 2), inv.components);
    try testing.expectEqual(@as(i64, 0), inv.genus);
    try testing.expectEqual([3]f64{ 4, 3, 2 }, inv.size);
    const expected: f64 = 24 - 3.5 * 2.5 * 1.5;
    try testing.expectApproxEqAbs(expected, inv.signed_volume, 1e-12);
}

test "open box preserves the expected volume and envelope" {
    const gpa = testing.allocator;
    var box = try primitives.box(gpa, 4, 3, 2, 1);
    defer box.deinit(gpa);
    var result = try apply(gpa, &box, 0.25, true, 2);
    defer result.deinit(gpa);
    var inv = try fm.Invariants.compute(gpa, &result);
    defer inv.deinit(gpa);
    try testing.expect(inv.isValidSolid());
    try testing.expectEqual(@as(usize, 1), inv.components);
    try testing.expectApproxEqAbs(24 - 3.5 * 2.5 * 1.75, inv.signed_volume, 1e-10);
    try testing.expectEqual([3]f64{ 4, 3, 2 }, inv.size);
}

test "open cylinder offsets side planes rather than scaling the bounding box" {
    const gpa = testing.allocator;
    var cylinder = try primitives.cylinder(gpa, 1, 2, 9, 1);
    defer cylinder.deinit(gpa);
    var result = try apply(gpa, &cylinder, 0.15, true, 2);
    defer result.deinit(gpa);
    var inv = try fm.Invariants.compute(gpa, &result);
    defer inv.deinit(gpa);
    const area: f64 = 4.5 * @sin(2 * std.math.pi / 9.0);
    const r_inner: f64 = 1 - 0.15 / @cos(std.math.pi / 9.0);
    try testing.expect(inv.isValidSolid());
    try testing.expectApproxEqAbs(area * (2 - 1.85 * r_inner * r_inner), inv.signed_volume, 1e-9);
}

test "collapsed and nonpositive shell offsets are rejected" {
    const gpa = testing.allocator;
    var box = try primitives.box(gpa, 3, 2, 1, 1);
    defer box.deinit(gpa);
    try testing.expectError(error.InvalidThickness, apply(gpa, &box, 0, false, 3));
    try testing.expectError(error.ImpossibleOffset, apply(gpa, &box, 0.5, false, 3));
    try testing.expectError(error.ImpossibleOffset, apply(gpa, &box, 1, true, 3));
}

test "shell opens a rounded cylinder rim and preserves its outside envelope" {
    const gpa = testing.allocator;
    var cylinder = try primitives.cylinder(gpa, 1, 2, 16, 1);
    defer cylinder.deinit(gpa);
    var rounded = try bevel.apply(gpa, &cylinder, .top_rim, 0.2, 3, 2);
    defer rounded.deinit(gpa);
    var result = try apply(gpa, &rounded, 0.1, true, 3);
    defer result.deinit(gpa);
    var inv = try fm.Invariants.compute(gpa, &result);
    defer inv.deinit(gpa);
    try testing.expect(inv.isValidSolid());
    try testing.expectEqual(@as(usize, 1), inv.components);
    try testing.expectEqual(@as(i64, 0), inv.genus);
    for (rounded.aabb().size().toArray(), inv.size) |expected, actual| {
        try testing.expectApproxEqAbs(expected, actual, 1e-9);
    }
}

test "closed shell offsets the sloped faces of a tetrahedron" {
    const gpa = testing.allocator;
    var tetra = try primitives.cone(gpa, 1, 0, 2, 3, 1);
    defer tetra.deinit(gpa);
    var source = try fm.Invariants.compute(gpa, &tetra);
    defer source.deinit(gpa);
    const inradius = 3 * source.volume / source.surface_area;
    const ratio = 1 - 0.1 / inradius;
    var result = try apply(gpa, &tetra, 0.1, false, 2);
    defer result.deinit(gpa);
    var inv = try fm.Invariants.compute(gpa, &result);
    defer inv.deinit(gpa);
    try testing.expect(inv.isValidSolid());
    try testing.expectApproxEqAbs(
        source.volume * (1 - ratio * ratio * ratio),
        inv.signed_volume,
        1e-12,
    );
    try testing.expectError(error.NoTopFace, apply(gpa, &tetra, 0.1, true, 2));
}
