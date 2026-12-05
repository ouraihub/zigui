//! Triangle contact tests for triangulated mesh boundaries.

const std = @import("std");
const Vec3 = @import("math.zig").Vec3;
const Aabb = @import("math.zig").Aabb;
const Tri = @import("Triangulator.zig").Tri;
const Allocator = std.mem.Allocator;
const eps = 1e-12;

const Facet = struct {
    ids: Tri,
    p: [3]Vec3,
    component: u32,
    n: Vec3,
    bounds: Aabb,

    fn lessThan(_: void, a: Facet, b: Facet) bool {
        return a.bounds.min.x < b.bounds.min.x;
    }
};

/// Detect intersecting triangles. When groups are provided, only test across groups.
/// The caller supplies valid triangle indices and one group ID per triangle.
pub fn intersects(
    gpa: Allocator,
    verts: []const Vec3,
    tris: []const Tri,
    groups: ?[]const u32,
) (Allocator.Error || error{InvalidGeometry})!bool {
    if (tris.len == 0) return false;
    var bounds: Aabb = .empty();
    for (tris) |t| for (t) |vi| {
        bounds.include(verts[vi]);
    };
    const size = bounds.size();
    const scale = @max(size.x, size.y, size.z);
    if (!std.math.isFinite(scale) or scale <= 0) return error.InvalidGeometry;
    const facets = try gpa.alloc(Facet, tris.len);
    defer gpa.free(facets);
    for (facets, tris, 0..) |*facet, t, i| {
        var p: [3]Vec3 = undefined;
        var box: Aabb = .empty();
        for (t, &p) |vi, *point| {
            point.* = verts[vi].sub(bounds.min).div(scale);
            box.include(point.*);
        }
        facet.* = .{
            .ids = t,
            .p = p,
            .component = if (groups) |ids| ids[i] else 0,
            .n = try normal(p),
            .bounds = box,
        };
    }
    // ponytail: sweep by X with AABB pruning; use a BVH if dense shells need it.
    std.sort.pdq(Facet, facets, {}, Facet.lessThan);
    for (facets, 0..) |*a, i| {
        for (facets[i + 1 ..]) |*b| {
            if (b.bounds.min.x > a.bounds.max.x + eps) break;
            if (groups != null and a.component == b.component) continue;
            if (!a.bounds.overlaps(b.bounds, eps)) continue;
            if (collides(a, b) or collides(b, a)) return true;
        }
    }
    return false;
}

fn normal(p: [3]Vec3) error{InvalidGeometry}!Vec3 {
    const a = p[1].sub(p[0]);
    const b = p[2].sub(p[0]);
    const n = a.cross(b);
    const magnitude = n.len();
    if (magnitude <= 0 or !std.math.isFinite(magnitude)) return error.InvalidGeometry;
    return n.div(magnitude);
}

fn collides(a: *const Facet, b: *const Facet) bool {
    var common_count: usize = 0;
    for (a.ids) |id| common_count += @intFromBool(contains(b.ids, id));
    if (common_count == 3) return true;
    for (a.p, 0..) |p, i| {
        const j = (i + 1) % 3;
        const q = a.p[j];
        const shared_p = contains(b.ids, a.ids[i]);
        const shared_q = contains(b.ids, a.ids[j]);
        if (shared_p and shared_q) continue;
        const dp = p.sub(b.p[0]).dot(b.n);
        const dq = q.sub(b.p[0]).dot(b.n);
        if (@abs(dp) <= eps and @abs(dq) <= eps) {
            if (coplanarContact(p, q, b, shared_p, shared_q)) return true;
        } else {
            // A segment meeting the plane only at its known shared endpoint is valid.
            if (shared_p or shared_q) continue;
            if (@min(dp, dq) > eps or @max(dp, dq) < -eps) continue;
            const t = std.math.clamp(dp / (dp - dq), 0, 1);
            const hit = p.lerp(q, t);
            for (b.p, 0..) |r, k| {
                if (side(r, b.p[(k + 1) % 3], hit, b.n) < -eps) break;
            } else return true;
        }
    }
    return false;
}

fn coplanarContact(p: Vec3, q: Vec3, b: *const Facet, shared_p: bool, shared_q: bool) bool {
    var lo: f64 = 0;
    var hi: f64 = 1;
    // Clip to the triangle's three inward half-planes.
    for (b.p, 0..) |r, k| {
        const s = b.p[(k + 1) % 3];
        const a = side(r, s, p, b.n);
        const z = side(r, s, q, b.n);
        if (a < -eps and z < -eps) return false;
        if (a < -eps) lo = @max(lo, a / (a - @max(z, 0)));
        if (z < -eps) hi = @min(hi, @max(a, 0) / (@max(a, 0) - z));
        if (lo > hi + eps) return false;
    }
    return if (shared_p) hi > eps else if (shared_q) lo < 1 - eps else true;
}

fn side(a: Vec3, b: Vec3, p: Vec3, nrm: Vec3) f64 {
    return b.sub(a).cross(p.sub(a)).dot(nrm);
}

fn contains(t: Tri, v: u32) bool {
    return t[0] == v or t[1] == v or t[2] == v;
}
