//! Solid clearance by bounding-volume search and shell containment.

const std = @import("std");
const math = @import("math.zig");
const Mesh = @import("Mesh.zig");
const components = @import("components.zig");
const Allocator = std.mem.Allocator;
const Vec3 = math.Vec3;
const Aabb = math.Aabb;
const query = @import("spatial_query.zig");
const Budget = query.Budget;
const Error = query.Error;
const surface = @import("spatial_facets.zig");
const Facet = surface.Facet;
const Witness = surface.Witness;
const contact_sq = surface.contact_sq;

/// Surface distance or collision report for a pair of solids.
pub const Clearance = struct {
    distance: f64,
    collision: bool,
    /// Surface witnesses, in argument order; absent on collision or for empty meshes.
    closest_a: ?Vec3 = null,
    closest_b: ?Vec3 = null,
    /// Signed per-axis AABB separation (negative on overlap), reported on collision.
    aabb_gap: ?Vec3 = null,
};

const empty_clearance: Clearance = .{ .distance = std.math.inf(f64), .collision = false };

fn boundsGap(a: Aabb, b: Aabb) Vec3 {
    return a.min.sub(b.max).max(b.min.sub(a.max));
}

fn collisionReport(a: *const Mesh, b: *const Mesh) Clearance {
    return .{ .distance = 0, .collision = true, .aabb_gap = boundsGap(a.aabb(), b.aabb()) };
}

fn boundsDistanceSq(a: Aabb, b: Aabb) f64 {
    return boundsGap(a, b).max(.zero).lenSq();
}

const Tree = struct {
    const Node = struct {
        bounds: Aabb,
        entries: union(enum) { leaf: struct { start: usize, len: usize }, children: [2]usize },
    };

    facets: []Facet,
    nodes: std.ArrayList(Node) = .empty,

    fn build(self: *Tree, gpa: Allocator, start: usize, end: usize) Allocator.Error!usize {
        const facets = self.facets[start..end];
        var bounds = Aabb.empty();
        for (facets) |f| {
            bounds.include(f.bounds.min);
            bounds.include(f.bounds.max);
        }
        const entries: @FieldType(Node, "entries") = if (facets.len <= 8)
            .{ .leaf = .{ .start = start, .len = facets.len } }
        else children: {
            const size = bounds.size();
            const axis: usize = if (size.x >= @max(size.y, size.z))
                0
            else if (size.y >= size.z) 1 else 2;
            std.sort.pdq(Facet, facets, axis, Facet.lessThan);
            const mid = start + facets.len / 2;
            break :children .{ .children = .{
                try self.build(gpa, start, mid),
                try self.build(gpa, mid, end),
            } };
        };
        const index = self.nodes.items.len;
        try self.nodes.append(gpa, .{ .bounds = bounds, .entries = entries });
        return index;
    }

    fn nearest(
        self: Tree,
        budget: *Budget,
        index: usize,
        a: Facet,
        lower: f64,
        best: *Witness,
    ) Error!void {
        try budget.visit();
        if (lower >= best.distance_sq) return;
        switch (self.nodes.items[index].entries) {
            .leaf => |leaf| for (self.facets[leaf.start..][0..leaf.len]) |b| {
                try budget.visit();
                const bound = boundsDistanceSq(a.bounds, b.bounds);
                if (bound >= best.distance_sq) continue;
                surface.nearestFacets(a, b, bound == 0, best);
                if (best.distance_sq < contact_sq) return;
            },
            .children => |children| {
                const x = boundsDistanceSq(a.bounds, self.nodes.items[children[0]].bounds);
                const y = boundsDistanceSq(a.bounds, self.nodes.items[children[1]].bounds);
                const first: usize = @intFromBool(y < x);
                try self.nearest(budget, children[first], a, @min(x, y), best);
                if (best.distance_sq >= contact_sq)
                    try self.nearest(budget, children[1 - first], a, @max(x, y), best);
            },
        }
    }
};

fn contained(
    gpa: Allocator,
    mesh: *const Mesh,
    other: []const Facet,
    bounds: Aabb,
    budget: *Budget,
) Error!bool {
    const parent = try gpa.alloc(u32, mesh.verts.items.len);
    defer gpa.free(parent);
    const seen = try gpa.alloc(bool, parent.len);
    defer gpa.free(seen);
    for (parent, 0..) |*p, i| p.* = @intCast(i);
    @memset(seen, false);
    for (0..mesh.faces.items.len) |fi| {
        const corners = mesh.faceCorners(fi);
        for (corners[1..]) |v| components.dsuUnion(parent, corners[0], v);
    }
    // With disjoint surfaces, membership is constant on each connected shell.
    for (0..mesh.faces.items.len) |fi| {
        const v = mesh.faceCorners(fi)[0];
        const root = components.dsuFind(parent, v);
        if (seen[root]) continue;
        seen[root] = true;
        const p = mesh.verts.items[v];
        if (!bounds.overlaps(.{ .min = p, .max = p }, 0)) continue;
        var angle: f64 = 0;
        // ponytail: sum all solid angles per shell sample, capped by the same query
        // budget as the surface search. Use a BVH ray test if this becomes a bottleneck.
        for (other) |f| {
            try budget.visit();
            if (f.normal.eql(.zero)) continue;
            const a = f.p[0].sub(p).normalized();
            const b = f.p[1].sub(p).normalized();
            const c = f.p[2].sub(p).normalized();
            angle += std.math.atan2(a.dot(b.cross(c)), 1 + a.dot(b) + b.dot(c) + c.dot(a));
        }
        // Inward cavity shells cancel the winding of the outer shell.
        if (@abs(angle) > std.math.pi) return true;
    }
    return false;
}

/// Euclidean distance between solids; contact, penetration and containment return zero.
/// An empty mesh has infinite clearance. Cavity shells must wind inward.
pub fn clearance(gpa: Allocator, a: *const Mesh, b: *const Mesh) Error!Clearance {
    if (a.faces.items.len == 0 or b.faces.items.len == 0) return empty_clearance;
    try query.validate(a);
    try query.validate(b);
    var budget: Budget = .{};
    var fa = try surface.makeFacets(gpa, a, &budget);
    defer fa.deinit(gpa);
    var fb = try surface.makeFacets(gpa, b, &budget);
    defer fb.deinit(gpa);

    var tree: Tree = .{ .facets = fb.items };
    defer tree.nodes.deinit(gpa);
    const root = try tree.build(gpa, 0, fb.items.len);
    const bounds_b = tree.nodes.items[root].bounds;
    var bounds_a = Aabb.empty();
    var best: Witness = .{};
    for (fa.items) |f| {
        try tree.nearest(&budget, root, f, boundsDistanceSq(f.bounds, bounds_b), &best);
        if (best.distance_sq < contact_sq) return collisionReport(a, b);
        bounds_a.include(f.bounds.min);
        bounds_a.include(f.bounds.max);
    }
    if (!std.math.isFinite(best.distance_sq)) return error.InvalidGeometry;
    if (bounds_a.overlaps(bounds_b, 0) and
        (try contained(gpa, a, fb.items, bounds_b, &budget) or
            try contained(gpa, b, fa.items, bounds_a, &budget))) return collisionReport(a, b);
    return .{
        .distance = @sqrt(best.distance_sq),
        .collision = false,
        .closest_a = best.a,
        .closest_b = best.b,
    };
}
