//! Conforming triangle refinement before nonlinear deformation.

const std = @import("std");
const geom = @import("zigui_forma_mesh");
const Allocator = std.mem.Allocator;
const Mesh = geom.Mesh;
const Triangulator = geom.Triangulator;
const Error = @import("boolean.zig").Error;
const rebuild = @import("mesh_rebuild.zig");

/// Triangulate, then subdivide both sides of shared edges in lockstep.
pub fn subdivide(gpa: Allocator, mesh: *const Mesh, target: f64, op_id: u32) Error!Mesh {
    var out: Mesh = .empty;
    errdefer out.deinit(gpa);
    try rebuild.copyAttributes(gpa, mesh, &out);
    try out.verts.appendSlice(gpa, mesh.verts.items);
    var tri: Triangulator = .empty;
    defer tri.deinit(gpa);
    for (mesh.faces.items, 0..) |face, fi| {
        const tris = try tri.run(gpa, mesh, fi);
        if (tris.len == 0) return error.InvalidGeometry;
        const source_uvs = rebuild.faceUvs(mesh, face);
        for (tris) |t| {
            const coords = if (source_uvs) |values|
                rebuild.triangleUvs(mesh.faceCorners(fi), values, t)
            else
                undefined;
            const mapped: ?[]const ?Mesh.Uv = if (source_uvs != null) &coords else null;
            try rebuild.addFaceLike(gpa, &out, &t, mapped, face, op_id);
        }
    }

    var faces: std.ArrayList(Mesh.Face) = .empty;
    defer faces.deinit(gpa);
    var corners: std.ArrayList(u32) = .empty;
    defer corners.deinit(gpa);
    var uvs: std.ArrayList(?Mesh.Uv) = .empty;
    defer uvs.deinit(gpa);
    var mids: std.AutoHashMapUnmanaged(u64, u32) = .empty;
    defer mids.deinit(gpa);
    for (0..4) |_| {
        // Four uniform passes keep neighboring faces conforming.
        // Denser warps would need adaptive shared-edge splits.
        if (out.faces.items.len > 10_000 or !hasLongEdge(&out, target * 1.15)) break;
        std.mem.swap(std.ArrayList(Mesh.Face), &out.faces, &faces);
        std.mem.swap(std.ArrayList(u32), &out.corners, &corners);
        std.mem.swap(std.ArrayList(?Mesh.Uv), &out.corner_uvs, &uvs);
        out.faces.clearRetainingCapacity();
        out.corners.clearRetainingCapacity();
        out.corner_uvs.clearRetainingCapacity();
        mids.clearRetainingCapacity();
        try out.reserve(gpa, 0, faces.items.len * 4, faces.items.len * 12);
        for (faces.items) |face| {
            const a, const b, const c = corners.items[face.start..][0..3].*;
            const ab = try midpoint(gpa, &out, &mids, a, b);
            const bc = try midpoint(gpa, &out, &mids, b, c);
            const ca = try midpoint(gpa, &out, &mids, c, a);
            const ids = [_][3]u32{
                .{ a, ab, ca },
                .{ ab, b, bc },
                .{ ca, bc, c },
                .{ ab, bc, ca },
            };
            var mapped: [4][3]?Mesh.Uv = undefined;
            if (uvs.items.len != 0) {
                const ua, const ub, const uc = uvs.items[face.start..][0..3].*;
                const uab = rebuild.mixUv(ua, ub, 0.5);
                const ubc = rebuild.mixUv(ub, uc, 0.5);
                const uca = rebuild.mixUv(uc, ua, 0.5);
                mapped = .{
                    .{ ua, uab, uca },
                    .{ uab, ub, ubc },
                    .{ uca, ubc, uc },
                    .{ uab, ubc, uca },
                };
            }
            for (ids, 0..) |t, i| {
                const coords: ?[]const ?Mesh.Uv = if (uvs.items.len > 0) &mapped[i] else null;
                try rebuild.addFaceLike(gpa, &out, &t, coords, face, op_id);
            }
        }
    }
    return out;
}

fn hasLongEdge(mesh: *const Mesh, target: f64) bool {
    const p = mesh.verts.items;
    for (0..mesh.faces.items.len) |fi| {
        const a, const b, const c = mesh.faceCorners(fi)[0..3].*;
        for ([_][2]u32{ .{ a, b }, .{ b, c }, .{ c, a } }) |e|
            if (p[e[0]].sub(p[e[1]]).lenSq() > target * target) return true;
    }
    return false;
}

fn midpoint(
    gpa: Allocator,
    mesh: *Mesh,
    mids: *std.AutoHashMapUnmanaged(u64, u32),
    a: u32,
    b: u32,
) Error!u32 {
    const entry = try mids.getOrPut(gpa, rebuild.edgeKey(a, b));
    if (!entry.found_existing) {
        const mid = mesh.verts.items[a].lerp(mesh.verts.items[b], 0.5);
        entry.value_ptr.* = try mesh.addVert(gpa, mid);
    }
    return entry.value_ptr.*;
}
