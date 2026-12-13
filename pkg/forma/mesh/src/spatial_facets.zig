//! Triangle generation and closest-point witnesses for solid clearance.

const std = @import("std");
const math = @import("math.zig");
const Mesh = @import("Mesh.zig");
const Triangulator = @import("Triangulator.zig");
const Allocator = std.mem.Allocator;
const Vec3 = math.Vec3;
const Aabb = math.Aabb;
const query = @import("spatial_query.zig");
const Budget = query.Budget;
const Error = query.Error;

/// Reference tolerance: less than 10 micrometers is contact.
pub const contact_sq = 1e-10;

/// World-space triangle and its bounds for clearance searches.
pub const Facet = struct {
    p: [3]Vec3,
    normal: Vec3,
    bounds: Aabb,

    /// Compare facet centers along the chosen split axis.
    pub fn lessThan(axis: usize, a: Facet, b: Facet) bool {
        return a.bounds.center().toArray()[axis] < b.bounds.center().toArray()[axis];
    }

    fn includesProjection(self: Facet, p: Vec3) bool {
        for (self.p, 0..) |a, i| {
            if (self.p[(i + 1) % 3].sub(a).cross(p.sub(a)).dot(self.normal) < 0) return false;
        }
        return true;
    }

    fn closestPoint(self: Facet, p: Vec3) struct { point: Vec3, distance_sq: f64 } {
        if (!self.normal.eql(.zero) and self.includesProjection(p)) {
            const height = p.sub(self.p[0]).dot(self.normal);
            return .{ .point = p.sub(self.normal.scale(height)), .distance_sq = height * height };
        }
        var best = self.p[0];
        var best_sq = std.math.inf(f64);
        for (self.p, 0..) |a, i| {
            const u = self.p[(i + 1) % 3].sub(a);
            const d = p.sub(a);
            const len_sq = u.lenSq();
            const t = if (len_sq > 0) std.math.clamp(d.dot(u) / len_sq, 0, 1) else 0;
            const offset = u.scale(t);
            const distance_sq = d.sub(offset).lenSq();
            if (distance_sq < best_sq) {
                best_sq = distance_sq;
                best = a.add(offset);
            }
        }
        return .{ .point = best, .distance_sq = best_sq };
    }

    fn piercedBy(self: Facet, other: Facet) bool {
        var height: [3]f64 = undefined;
        for (&height, other.p) |*h, p| h.* = p.sub(self.p[0]).dot(self.normal);
        for (height, 0..) |a, i| {
            const j = (i + 1) % 3;
            const b = height[j];
            if (a == b or @min(a, b) > 0 or @max(a, b) < 0) continue;
            if (self.includesProjection(other.p[i].lerp(other.p[j], a / (a - b)))) return true;
        }
        return false;
    }
};

/// Return a caller-owned list of triangles for one mesh.
pub fn makeFacets(gpa: Allocator, mesh: *const Mesh, budget: *Budget) Error!std.ArrayList(Facet) {
    var facets: std.ArrayList(Facet) = .empty;
    errdefer facets.deinit(gpa);
    var tri: Triangulator = .empty;
    defer tri.deinit(gpa);
    const verts = mesh.verts.items;
    for (0..mesh.faces.items.len) |fi| {
        const tris = try query.faceTris(gpa, mesh, fi, &tri, budget);
        if (tris.len == 0) return error.InvalidGeometry;
        for (tris) |ids| {
            const p = [3]Vec3{ verts[ids[0]], verts[ids[1]], verts[ids[2]] };
            const n = query.triNormal(verts, ids);
            const len = n.len();
            if (!std.math.isFinite(len)) return error.InvalidGeometry;
            try facets.append(gpa, .{
                .p = p,
                .normal = if (len > 0) n.div(len) else .zero,
                .bounds = .{ .min = p[0].min(p[1]).min(p[2]), .max = p[0].max(p[1]).max(p[2]) },
            });
        }
    }
    return facets;
}

/// Best known surface pair in argument order.
pub const Witness = struct {
    distance_sq: f64 = std.math.inf(f64),
    a: Vec3 = .zero,
    b: Vec3 = .zero,

    fn consider(self: *Witness, distance_sq: f64, a: Vec3, b: Vec3) void {
        if (distance_sq < self.distance_sq)
            self.* = .{ .distance_sq = distance_sq, .a = a, .b = b };
    }
};

/// Refine the current witness with face, vertex and edge tests.
pub fn nearestFacets(a: Facet, b: Facet, bounds_overlap: bool, best: *Witness) void {
    // A crossing can pierce a face without any vertex or edge pair touching.
    if (bounds_overlap and (a.piercedBy(b) or b.piercedBy(a))) {
        best.distance_sq = 0;
        return;
    }
    for (a.p, b.p) |p, q| {
        const on_a = a.closestPoint(q);
        const on_b = b.closestPoint(p);
        best.consider(on_a.distance_sq, on_a.point, q);
        best.consider(on_b.distance_sq, p, on_b.point);
    }
    if (best.distance_sq < contact_sq) return;
    // Endpoints are already covered by vertex/face tests; check only interior edge pairs.
    for (a.p, 0..) |p, i| {
        const u = a.p[(i + 1) % 3].sub(p);
        for (b.p, 0..) |q, j| {
            const v = b.p[(j + 1) % 3].sub(q);
            const n = u.cross(v);
            const denom = n.lenSq();
            if (denom == 0) continue;
            const d = q.sub(p);
            const s = d.cross(v).dot(n) / denom;
            const t = d.cross(u).dot(n) / denom;
            if (s > 0 and s < 1 and t > 0 and t < 1) {
                const us = u.scale(s);
                const vt = v.scale(t);
                const distance_sq = us.sub(vt).sub(d).lenSq();
                // Compare in local coordinates before reconstructing world-space points.
                if (distance_sq < best.distance_sq)
                    best.* = .{ .distance_sq = distance_sq, .a = p.add(us), .b = q.add(vt) };
            }
        }
    }
}
