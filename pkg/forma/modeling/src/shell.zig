//! Hollow a solid with exact supporting-plane offsets for convex geometry.
const std = @import("std");
const fm = @import("zigui_forma_mesh");
const boolean = @import("boolean.zig");
const hull = @import("shell_hull.zig");
const surface = @import("surface_features.zig");
const Allocator = std.mem.Allocator;
const Mesh = fm.Mesh;

pub const Error = hull.Error || boolean.Error || error{ InvalidThickness, NoTopFace };

/// `open_top` removes the roof at maximum Z; a pointed top has no roof to remove.
/// The input must be a single closed boundary. The nonconvex inset is approximate
/// and rejects offsets that require changing the cavity topology.
/// The returned mesh is owned by the caller.
pub fn apply(
    gpa: Allocator,
    mesh: *const Mesh,
    thickness: f64,
    open_top: bool,
    op_id: u32,
) Error!Mesh {
    if (!std.math.isFinite(thickness) or thickness <= 0) return error.InvalidThickness;
    const shape = hull.Shape.init(gpa, mesh) catch |err| switch (err) {
        error.UnsupportedGeometry => return applyNonconvex(gpa, mesh, thickness, open_top, op_id),
        inline else => |e| return e,
    };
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

fn applyNonconvex(gpa: Allocator, mesh: *const Mesh, thickness: f64, open_top: bool, op_id: u32) Error!Mesh {
    // Shape.init has validated the source but also reports multiple shells as unsupported.
    var source = try fm.Invariants.compute(gpa, mesh);
    defer source.deinit(gpa);
    if (source.components != 1) return error.UnsupportedGeometry;

    const bb = mesh.aabb();
    const eps = @max(bb.size().len() * 2e-10, 1e-12);
    if (thickness <= 4 * eps) return error.ImpossibleOffset;

    var skin = mesh.*;
    var sides: std.ArrayList(Mesh.Face) = .empty;
    defer sides.deinit(gpa);
    if (open_top) {
        // Omit only the horizontal roof at max Z, not any nearby lower ledges.
        try sides.ensureTotalCapacity(gpa, mesh.faces.items.len);
        for (mesh.faces.items, 0..) |face, fi| {
            if (!isRoofFace(mesh, fi, bb.max.z, eps)) sides.appendAssumeCapacity(face);
        }
        if (sides.items.len == mesh.faces.items.len) return error.NoTopFace;
        // Solidify checks the generated boundary, which no longer includes the roof.
        try checkSourceIntersections(gpa, mesh);
        skin.faces = sides;
    }

    var out = surface.solidify(gpa, &skin, thickness, -1, false, op_id) catch |err| switch (err) {
        error.InvalidSurface, error.EmptyMesh => return error.InvalidSolid,
        error.InvalidAngle, error.InvalidMargin, error.InvalidRatio, error.InvalidOffset => unreachable,
        inline else => |e| return e,
    };
    errdefer out.deinit(gpa);
    try hull.checkResult(gpa, &out, source.volume, if (open_top) 1 else 2);
    const bounds = out.aabb();
    for (bb.min.sub(bounds.min).toArray(), bounds.max.sub(bb.max).toArray()) |lo, hi| {
        if (lo > eps or hi > eps) return error.ImpossibleOffset;
    }
    // Contact checks alone do not distinguish a contained cavity from an exterior shell.
    if (!open_top and try fm.components.shellOverlap(gpa, &out) != .none) return error.ImpossibleOffset;
    return out;
}

fn isRoofFace(mesh: *const Mesh, fi: usize, top: f64, eps: f64) bool {
    if (mesh.faceNormal(fi).sub(.unit_z).len() > 1e-12) return false;
    for (mesh.faceCorners(fi)) |v| {
        if (@abs(mesh.verts.items[v].z - top) > eps) return false;
    }
    return true;
}

fn checkSourceIntersections(gpa: Allocator, mesh: *const Mesh) Error!void {
    var tri: fm.Triangulator = .empty;
    defer tri.deinit(gpa);
    var tris: std.ArrayList(fm.Triangulator.Tri) = .empty;
    defer tris.deinit(gpa);
    for (mesh.faces.items, 0..) |_, fi| try tris.appendSlice(gpa, try tri.run(gpa, mesh, fi));
    if (fm.intersections.intersects(gpa, mesh.verts.items, tris.items, null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidGeometry => return error.InvalidSolid,
    }) return error.InvalidSolid;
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

test "concave prism shells preserve the envelope and reject collapsed walls" {
    const gpa = testing.allocator;
    const profile = @import("profile_prims.zig");
    var prism = try profile.extrude2d(gpa, &.{ .{ 0, 0 }, .{ 4, 0 }, .{ 4, 2 }, .{ 2, 2 }, .{ 2, 4 }, .{ 0, 4 } }, &.{}, 0, 3, 1);
    defer prism.deinit(gpa);

    var volumes: [2]f64 = undefined;
    for ([_]bool{ true, false }, [_]usize{ 1, 2 }, &volumes) |open, components, *volume| {
        var result = try apply(gpa, &prism, 0.25, open, 2);
        defer result.deinit(gpa);
        var inv = try fm.Invariants.compute(gpa, &result);
        defer inv.deinit(gpa);
        try testing.expect(inv.isValidSolid());
        try testing.expectEqual(components, inv.components);
        try testing.expectEqual([3]f64{ 0, 0, 0 }, inv.bbox_min);
        try testing.expectEqual([3]f64{ 4, 4, 3 }, inv.bbox_max);
        try testing.expect(inv.signed_volume < 18); // More than half the prism is hollow.
        volume.* = inv.signed_volume;
        try testing.expectError(error.ImpossibleOffset, apply(gpa, &prism, 1.1, open, 3));
    }
    try testing.expect(volumes[0] < volumes[1]);

    prism.rotateDeg(10, 0, 0);
    try testing.expectError(error.NoTopFace, apply(gpa, &prism, 0.25, true, 2));
}
