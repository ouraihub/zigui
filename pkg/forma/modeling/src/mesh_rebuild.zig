//! Bounds and face attributes shared by topology-changing mesh transforms.

const std = @import("std");
const geom = @import("zigui_forma_mesh");
const Allocator = std.mem.Allocator;
const Mesh = geom.Mesh;
const Vec3 = geom.Vec3;
const Error = @import("boolean.zig").Error;

/// Require nonempty geometry with finite coordinates and spans.
pub fn bounds(mesh: *const Mesh) Error!geom.Aabb {
    if (mesh.faces.items.len == 0 or mesh.verts.items.len == 0) return error.InvalidGeometry;
    for (mesh.verts.items) |p| if (!p.isFinite()) return error.InvalidGeometry;
    const bb = mesh.aabb();
    if (!bb.size().isFinite()) return error.InvalidGeometry;
    return bb;
}

/// Compute the midpoint without summing two potentially large coordinates.
pub fn centered(bb: geom.Aabb) Vec3 {
    return bb.min.add(bb.size().scale(0.5));
}

/// Copy just the face attribute tables; their indices are retained on rebuilt faces.
pub fn copyAttributes(gpa: Allocator, src: *const Mesh, dst: *Mesh) Error!void {
    dst.next_lineage = src.next_lineage;
    dst.tag_bytes = try src.tag_bytes.clone(gpa);
    dst.tag_spans = try src.tag_spans.clone(gpa);
    for (src.materials.items) |mat| _ = try dst.addMaterial(gpa, mat);
}

/// Append a face with fresh lineage, borrowed source attributes and optional corner UVs.
pub fn addFaceLike(
    gpa: Allocator,
    mesh: *Mesh,
    ids: []const u32,
    uvs: ?[]const ?Mesh.Uv,
    src: Mesh.Face,
    op_id: u32,
) Error!void {
    const fi = try mesh.addFace(gpa, ids, op_id, null);
    const face = &mesh.faces.items[fi];
    face.mat_id = src.mat_id;
    face.tag_ids = src.tag_ids;
    face.tag_count = src.tag_count;
    face.smooth = src.smooth;
    if (uvs) |values| {
        try mesh.ensureUvs(gpa);
        @memcpy(mesh.corner_uvs.items[face.start..][0..face.len], values);
    }
}

/// Borrow a face’s corner UVs until the mesh is modified.
pub fn faceUvs(mesh: *const Mesh, face: Mesh.Face) ?[]const ?Mesh.Uv {
    return if (mesh.hasUvs()) mesh.corner_uvs.items[face.start..][0..face.len] else null;
}

/// Map a source polygon’s UVs to a triangle from its triangulation.
pub fn triangleUvs(ids: []const u32, uvs: []const ?Mesh.Uv, tri: [3]u32) [3]?Mesh.Uv {
    var out: [3]?Mesh.Uv = undefined;
    for (tri, &out) |id, *uv| uv.* = uvs[std.mem.findScalar(u32, ids, id).?];
    return out;
}

/// Interpolate along an edge only when both corners have UVs.
pub fn mixUv(a: ?Mesh.Uv, b: ?Mesh.Uv, t: f64) ?Mesh.Uv {
    const u = a orelse return null;
    const v = b orelse return null;
    const x: f32 = @floatCast(t);
    return .{ u[0] + (v[0] - u[0]) * x, u[1] + (v[1] - u[1]) * x };
}

/// Identify an undirected edge by its two vertex indices.
pub fn edgeKey(a: u32, b: u32) u64 {
    return (@as(u64, @min(a, b)) << 32) | @max(a, b);
}
