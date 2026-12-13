//! Input validation, work limits and triangulation for spatial queries.

const std = @import("std");
const math = @import("math.zig");
const Mesh = @import("Mesh.zig");
const Triangulator = @import("Triangulator.zig");
const Allocator = std.mem.Allocator;
const Vec3 = math.Vec3;

/// Geometry, resource limit and scratch allocation failures.
pub const Error = Allocator.Error || error{ InvalidGeometry, SpatialLimit };

/// Work limits shared by every face and search in a single spatial query.
pub const Budget = struct {
    ears: usize = 60_000_000,
    comparisons: usize = 8_000_000,

    /// Charge one surface comparison or shell winding contribution.
    pub fn visit(self: *Budget) Error!void {
        if (self.comparisons == 0) return error.SpatialLimit;
        self.comparisons -= 1;
    }
};

/// Reject non-finite vertices and meshes exceeding the query size limit.
pub fn validate(mesh: *const Mesh) Error!void {
    if (mesh.corners.items.len > 800_000 or mesh.verts.items.len > 800_000)
        return error.SpatialLimit;
    for (mesh.verts.items) |v| if (!v.isFinite()) return error.InvalidGeometry;
}

/// Triangulate a face within budget. The result borrows the triangulator’s scratch space.
pub fn faceTris(
    gpa: Allocator,
    mesh: *const Mesh,
    fi: usize,
    tri: *Triangulator,
    budget: *Budget,
) Error![]const Triangulator.Tri {
    const n = mesh.faces.items[fi].len;
    if (n > 4) {
        // Charge the ear clipper's worst case before entering it (including on wasm32).
        if (n > 1024) return error.SpatialLimit;
        const cost = @as(usize, n) * n * (n + 3) / 3;
        if (cost > budget.ears) return error.SpatialLimit;
        budget.ears -= cost;
    }
    const tris = try tri.run(gpa, mesh, fi);
    if (n == 4) {
        // The shorter diagonal can lie outside a concave quad. Prefer the other
        // one if it gives two triangles with agreeing normals.
        const verts = mesh.verts.items;
        if (triNormal(verts, tris[0]).dot(triNormal(verts, tris[1])) < 0) {
            const a, const b, const c = tris[0];
            const d = tris[1][2];
            const t0: Triangulator.Tri = .{ b, c, d };
            const t1: Triangulator.Tri = .{ b, d, a };
            if (triNormal(verts, t0).dot(triNormal(verts, t1)) > 0) {
                tri.tris.items[0] = t0;
                tri.tris.items[1] = t1;
            }
        }
    }
    return tris;
}

/// Unnormalized directed normal of an indexed triangle.
pub fn triNormal(verts: []const Vec3, ids: Triangulator.Tri) Vec3 {
    return verts[ids[1]].sub(verts[ids[0]]).cross(verts[ids[2]].sub(verts[ids[0]]));
}
