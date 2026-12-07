//! Horizontal sections and solid clearance for finite, consistently wound closed meshes.

const std = @import("std");
const math = @import("math.zig");
const Mesh = @import("Mesh.zig");
const Triangulator = @import("Triangulator.zig");
const components = @import("components.zig");
const Allocator = std.mem.Allocator;
const Vec3 = math.Vec3;
const Aabb = math.Aabb;

pub const Error = Allocator.Error || error{ InvalidGeometry, SpatialLimit };

pub const Section = struct {
    loops: usize = 0,
    area: f64 = 0,
    perimeter: f64 = 0,
    min: [2]f64 = @splat(0),
    max: [2]f64 = @splat(0),
};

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
const contact_sq = 1e-10; // Reference tolerance: less than 10 micrometers is contact.
const no_edge = std.math.maxInt(u64);

const Budget = struct {
    ears: usize = 60_000_000,
    comparisons: usize = 8_000_000,

    fn visit(self: *Budget) Error!void {
        if (self.comparisons == 0) return error.SpatialLimit;
        self.comparisons -= 1;
    }
};

fn validate(mesh: *const Mesh) Error!void {
    if (mesh.corners.items.len > 800_000 or mesh.verts.items.len > 800_000)
        return error.SpatialLimit;
    for (mesh.verts.items) |v| if (!v.isFinite()) return error.InvalidGeometry;
}

fn faceTris(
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

fn triNormal(verts: []const Vec3, ids: Triangulator.Tri) Vec3 {
    return verts[ids[1]].sub(verts[ids[0]]).cross(verts[ids[2]].sub(verts[ids[0]]));
}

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
    try validate(mesh);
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
        for (try faceTris(gpa, mesh, fi, &tri, &budget)) |ids| {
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
            area2 += (a[0] - origin[0]) * (b[1] - origin[1]) - (a[1] - origin[1]) * (b[0] - origin[0]);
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
    if (!std.math.isFinite(out.area) or !std.math.isFinite(out.perimeter)) return error.InvalidGeometry;
    return out;
}

const Facet = struct {
    p: [3]Vec3,
    normal: Vec3,
    bounds: Aabb,

    fn lessThan(axis: usize, a: Facet, b: Facet) bool {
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

fn makeFacets(gpa: Allocator, mesh: *const Mesh, budget: *Budget) Error!std.ArrayList(Facet) {
    var facets: std.ArrayList(Facet) = .empty;
    errdefer facets.deinit(gpa);
    var tri: Triangulator = .empty;
    defer tri.deinit(gpa);
    const verts = mesh.verts.items;
    for (0..mesh.faces.items.len) |fi| {
        const tris = try faceTris(gpa, mesh, fi, &tri, budget);
        if (tris.len == 0) return error.InvalidGeometry;
        for (tris) |ids| {
            const p = [3]Vec3{ verts[ids[0]], verts[ids[1]], verts[ids[2]] };
            const n = triNormal(verts, ids);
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

const Witness = struct {
    distance_sq: f64 = std.math.inf(f64),
    a: Vec3 = .zero,
    b: Vec3 = .zero,

    fn consider(self: *Witness, distance_sq: f64, a: Vec3, b: Vec3) void {
        if (distance_sq < self.distance_sq) self.* = .{ .distance_sq = distance_sq, .a = a, .b = b };
    }
};

fn nearestFacets(a: Facet, b: Facet, bounds_overlap: bool, best: *Witness) void {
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
            const axis: usize = if (size.x >= @max(size.y, size.z)) 0 else if (size.y >= size.z) 1 else 2;
            std.sort.pdq(Facet, facets, axis, Facet.lessThan);
            const mid = start + facets.len / 2;
            break :children .{ .children = .{ try self.build(gpa, start, mid), try self.build(gpa, mid, end) } };
        };
        const index = self.nodes.items.len;
        try self.nodes.append(gpa, .{ .bounds = bounds, .entries = entries });
        return index;
    }

    fn nearest(self: Tree, budget: *Budget, index: usize, a: Facet, lower: f64, best: *Witness) Error!void {
        try budget.visit();
        if (lower >= best.distance_sq) return;
        switch (self.nodes.items[index].entries) {
            .leaf => |leaf| for (self.facets[leaf.start..][0..leaf.len]) |b| {
                try budget.visit();
                const bound = boundsDistanceSq(a.bounds, b.bounds);
                if (bound >= best.distance_sq) continue;
                nearestFacets(a, b, bound == 0, best);
                if (best.distance_sq < contact_sq) return;
            },
            .children => |children| {
                const x = boundsDistanceSq(a.bounds, self.nodes.items[children[0]].bounds);
                const y = boundsDistanceSq(a.bounds, self.nodes.items[children[1]].bounds);
                const first: usize = @intFromBool(y < x);
                try self.nearest(budget, children[first], a, @min(x, y), best);
                if (best.distance_sq >= contact_sq) try self.nearest(budget, children[1 - first], a, @max(x, y), best);
            },
        }
    }
};

fn contained(gpa: Allocator, mesh: *const Mesh, other: []const Facet, bounds: Aabb, budget: *Budget) Error!bool {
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
    try validate(a);
    try validate(b);
    var budget: Budget = .{};
    var fa = try makeFacets(gpa, a, &budget);
    defer fa.deinit(gpa);
    var fb = try makeFacets(gpa, b, &budget);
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
    return .{ .distance = @sqrt(best.distance_sq), .collision = false, .closest_a = best.a, .closest_b = best.b };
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
    try testing.expectEqual(empty_clearance, try clearance(gpa, &outer, &Mesh.empty));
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
