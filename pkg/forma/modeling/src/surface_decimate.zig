//! Quadric-ranked contractions with a link condition and triangle-normal checks.
const std = @import("std");
const fm = @import("zigui_forma_mesh");
const surface = @import("surface_features.zig");
const Mesh = fm.Mesh;
const Vec3 = fm.Vec3;
const Allocator = std.mem.Allocator;
const Error = surface.Error;
const none = std.math.maxInt(u32);
const Tri = struct { v: [3]u32, src: u32, uv: [3]?Mesh.Uv = @splat(null), alive: bool = true };

const Quadric = struct {
    q: [10]f64 = @splat(0),

    fn addPlane(self: *Quadric, n: Vec3, p: Vec3, weight: f64) void {
        const plane = n.toArray() ++ [1]f64{-n.dot(p)};
        var k: usize = 0;
        for (plane, 0..) |a, i| {
            for (plane[i..]) |b| {
                self.q[k] += a * b * weight;
                k += 1;
            }
        }
    }

    fn sum(a: Quadric, b: Quadric) Quadric {
        var r: Quadric = undefined;
        for (&r.q, a.q, b.q) |*q, x, y| q.* = x + y;
        return r;
    }

    fn cost(self: Quadric, p: Vec3) f64 {
        const q = self.q;
        const x, const y, const z = p.toArray();
        return @max(0, q[0] * x * x + 2 * x * (q[1] * y + q[2] * z + q[3]) + q[4] * y * y +
            2 * y * (q[5] * z + q[6]) + q[7] * z * z + 2 * q[8] * z + q[9]);
    }

    /// Minimize the quadratic on the edge segment to avoid unbounded point placement.
    fn bestT(self: Quadric, a: Vec3, b: Vec3) f64 {
        const q = self.q;
        const d = b.sub(a);
        const x: Vec3 = .init(q[0], q[1], q[2]);
        const y: Vec3 = .init(q[1], q[4], q[5]);
        const z: Vec3 = .init(q[2], q[5], q[7]);
        const curvature = d.dot(.init(x.dot(d), y.dot(d), z.dot(d)));
        const slope = d.dot(.init(x.dot(a) + q[3], y.dot(a) + q[6], z.dot(a) + q[8]));
        if (curvature > 1e-24) return std.math.clamp(-slope / curvature, 0, 1);
        return if (slope < -1e-24) 1 else if (slope > 1e-24) 0 else 0.5;
    }
};

const Edge = struct {
    a: u32,
    b: u32,
    count: u8 = 1,
    winding: bool,
};
const Candidate = struct {
    a: u32,
    b: u32,
    q: Quadric,
    t: f64,
    cost: f64,
    len: f64,

    fn less(_: void, a: Candidate, b: Candidate) bool {
        if (a.cost != b.cost) return a.cost < b.cost;
        if (a.len != b.len) return a.len < b.len;
        return a.a < b.a or (a.a == b.a and a.b < b.b);
    }
};
const Vert = struct {
    p: Vec3,
    q: Quadric = .{},
    incident: std.ArrayList(u32) = .empty,
    uv: ?Mesh.Uv = null,
    mat: ?u16 = null,
    locked: bool = false,
    split_uv: bool = false,
    moved: bool = false,
    touched: bool = false,
};

fn triNormal(p: [3]Vec3) Vec3 {
    return p[1].sub(p[0]).cross(p[2].sub(p[0]));
}

fn uvEqual(a: ?Mesh.Uv, b: ?Mesh.Uv) bool {
    const x = a orelse return b == null;
    const y = b orelse return false;
    return x[0] == y[0] and x[1] == y[1];
}

fn mixUv(a: ?Mesh.Uv, b: ?Mesh.Uv, ratio: f64) ?Mesh.Uv {
    const x = a orelse return null;
    const y = b orelse return null;
    return .{
        @floatCast(@as(f64, x[0]) + (@as(f64, y[0]) - x[0]) * ratio),
        @floatCast(@as(f64, x[1]) + (@as(f64, y[1]) - x[1]) * ratio),
    };
}

fn uvArea(a: [3]?Mesh.Uv) f64 {
    const p = a[0] orelse return 0;
    const q = a[1] orelse return 0;
    const r = a[2] orelse return 0;
    return (@as(f64, q[0]) - p[0]) * (@as(f64, r[1]) - p[1]) -
        (@as(f64, q[1]) - p[1]) * (@as(f64, r[0]) - p[0]);
}

/// Reduce the triangle budget while preserving oriented manifold edges. Boundaries,
/// material borders and vertices with split UVs are held fixed. The target is best effort.
pub fn apply(gpa: Allocator, mesh: *const Mesh, ratio: f64, target_faces: ?usize, op_id: u32) Error!Mesh {
    if (!std.math.isFinite(ratio)) return error.InvalidRatio;
    if (mesh.faces.items.len == 0 or mesh.verts.items.len == 0) return error.EmptyMesh;
    var total: usize = 0;
    for (mesh.faces.items) |f| {
        if (f.len < 3) return error.InvalidSurface;
        total += f.len - 2;
    }
    const frac = std.math.clamp(ratio, 0.05, 1);
    const target = @max(4, target_faces orelse @as(usize, @intFromFloat(@round(@as(f64, @floatFromInt(total)) * frac))));
    if (total <= target) return mesh.clone(gpa);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const scratch = arena.allocator();
    const bb = mesh.aabb();
    const size = bb.size();
    const scale = @max(size.x, size.y, size.z);
    if (!(scale > 0) or !std.math.isFinite(scale)) return error.InvalidSurface;
    const verts = try scratch.alloc(Vert, mesh.verts.items.len);
    for (verts, mesh.verts.items) |*v, p| {
        if (!p.isFinite()) return error.InvalidSurface;
        v.* = .{ .p = p.sub(bb.min).div(scale) };
    }
    const tris = try scratch.alloc(Tri, total);
    var triangulator: fm.Triangulator = .empty;
    defer triangulator.deinit(scratch);
    var ti: usize = 0;
    for (mesh.faces.items, 0..) |f, fi| {
        const from = try triangulator.run(scratch, mesh, fi);
        if (from.len != f.len - 2) return error.InvalidSurface;
        const view = mesh.faceCorners(fi);
        const normal = mesh.faceNormal(fi);
        for (view, f.start..) |v, c| {
            const x = &verts[v];
            const uv = if (mesh.hasUvs()) mesh.corner_uvs.items[c] else null;
            if (uv) |xy| for (xy) |component| {
                if (!std.math.isFinite(component)) return error.InvalidSurface;
            };
            if (x.mat) |mat| {
                x.split_uv = x.split_uv or !uvEqual(x.uv, uv);
                x.locked = x.locked or mat != f.mat_id or x.split_uv;
            } else {
                x.mat = f.mat_id;
                x.uv = uv;
            }
        }
        for (from) |t| {
            const p = verts[t[0]].p;
            const n = triNormal(.{ p, verts[t[1]].p, verts[t[2]].p });
            const area = n.len();
            if (!(area > 0) or !std.math.isFinite(area) or n.dot(normal) <= 0) return error.InvalidSurface;
            for (t) |v| verts[v].q.addPlane(n.div(area), p, area);
            tris[ti] = .{ .v = t, .src = @intCast(fi) };
            if (mesh.hasUvs()) for (t, &tris[ti].uv) |v, *uv| {
                const corner = std.mem.findScalar(u32, view, v).?;
                uv.* = mesh.corner_uvs.items[f.start + corner];
            };
            ti += 1;
        }
    }

    // Independent contractions can share a pass; rebuild adjacency between passes instead of
    // maintaining mutable topology and stale candidates in a heap.
    var edges: std.AutoHashMapUnmanaged(u64, Edge) = .empty;
    var candidates: std.ArrayList(Candidate) = .empty;
    var live = total;
    while (live > target) {
        edges.clearRetainingCapacity();
        candidates.clearRetainingCapacity();
        for (verts) |*v| {
            v.incident.clearRetainingCapacity();
            v.touched = false;
        }
        for (tris, 0..) |t, i| {
            if (!t.alive) continue;
            for (t.v, 0..) |a, j| {
                try verts[a].incident.append(scratch, @intCast(i));
                const b = t.v[(j + 1) % 3];
                const key = (@as(u64, @min(a, b)) << 32) | @max(a, b);
                const entry = try edges.getOrPut(scratch, key);
                if (!entry.found_existing) {
                    entry.value_ptr.* = .{ .a = @min(a, b), .b = @max(a, b), .winding = a < b };
                } else {
                    const e = entry.value_ptr;
                    e.count = if (e.count != 1 or e.winding == (a < b)) 3 else 2;
                }
            }
        }
        var it = edges.valueIterator();
        while (it.next()) |edge| {
            if (edge.count != 2) {
                verts[edge.a].locked = true;
                verts[edge.b].locked = true;
            }
        }
        it = edges.valueIterator();
        while (it.next()) |e| {
            const a = verts[e.a];
            const b = verts[e.b];
            if (a.locked or b.locked or (a.uv == null) != (b.uv == null)) continue;
            const q = a.q.sum(b.q);
            const t = q.bestT(a.p, b.p);
            try candidates.append(scratch, .{ .a = e.a, .b = e.b, .q = q, .t = t, .cost = q.cost(a.p.lerp(b.p, t)), .len = b.p.sub(a.p).lenSq() });
        }
        std.sort.pdq(Candidate, candidates.items, {}, Candidate.less);
        const before = live;
        for (candidates.items) |c| {
            if (live <= target) break;
            if (verts[c.a].touched or verts[c.b].touched) continue;
            const p = verts[c.a].p.lerp(verts[c.b].p, c.t);
            if (!canCollapse(verts, tris, c, p)) continue;
            for ([_]u32{ c.a, c.b }) |v| for (verts[v].incident.items) |i| {
                for (tris[i].v) |w| verts[w].touched = true;
            };
            for (verts[c.b].incident.items) |i| {
                const tri = &tris[i];
                if (contains(tri.v, c.a)) {
                    tri.alive = false;
                    live -= 1;
                } else {
                    for (&tri.v) |*v| if (v.* == c.b) {
                        v.* = c.a;
                    };
                }
            }
            verts[c.a].p = p;
            verts[c.a].moved = true;
            verts[c.a].q = c.q;
            verts[c.a].uv = mixUv(verts[c.a].uv, verts[c.b].uv, c.t);
        }
        if (live == before) break;
    }
    if (live == total) return mesh.clone(gpa);

    var out = try mesh.cloneTables(gpa);
    errdefer out.deinit(gpa);
    const remap = try scratch.alloc(u32, verts.len);
    @memset(remap, none);
    for (tris) |t| {
        if (!t.alive) continue;
        var ids: [3]u32 = undefined;
        for (t.v, &ids) |v, *id| {
            if (remap[v] == none) {
                const p = if (verts[v].moved) verts[v].p.scale(scale).add(bb.min) else mesh.verts.items[v];
                if (!p.isFinite()) return error.InvalidSurface;
                remap[v] = try out.addVert(gpa, p);
            }
            id.* = remap[v];
        }
        const fi = try out.addFace(gpa, &ids, op_id, null);
        const src = mesh.faces.items[t.src];
        const dst = &out.faces.items[fi];
        dst.tag_ids = src.tag_ids;
        dst.tag_count = src.tag_count;
        dst.mat_id = src.mat_id;
        dst.smooth = src.smooth;
        if (mesh.hasUvs()) {
            try out.ensureUvs(gpa);
            for (t.v, t.uv, 0..) |v, src_uv, i| {
                const uv = if (verts[v].split_uv) src_uv else verts[v].uv;
                out.corner_uvs.items[dst.start + i] = uv;
            }
        }
    }
    return out;
}

fn contains(t: [3]u32, v: u32) bool {
    return t[0] == v or t[1] == v or t[2] == v;
}

fn canCollapse(verts: []const Vert, tris: []const Tri, c: Candidate, p: Vec3) bool {
    const u = verts[c.a].incident.items;
    const v = verts[c.b].incident.items;
    var opposite: [2]u32 = undefined;
    var count: usize = 0;
    for (u) |i| if (contains(tris[i].v, c.b)) {
        if (count == 2) return false;
        for (tris[i].v) |w| if (w != c.a and w != c.b) {
            opposite[count] = w;
            count += 1;
        };
    };
    if (count != 2 or opposite[0] == opposite[1]) return false;
    for (u) |i| {
        const t = tris[i].v;
        if (contains(t, c.b)) continue;
        // A shared neighbor other than the two opposites would pinch the vertex link.
        for (t) |w| {
            if (w == c.a or contains(.{ opposite[0], opposite[1], c.a }, w)) continue;
            for (v) |j| if (contains(tris[j].v, w)) return false;
        }
        // Also check the shared *edge* of the two link vertices (e.g. a tetrahedron).
        if (contains(t, opposite[0]) and contains(t, opposite[1])) {
            for (v) |j| {
                if (contains(tris[j].v, opposite[0]) and contains(tris[j].v, opposite[1])) return false;
            }
        }
    }
    const merged_uv = mixUv(verts[c.a].uv, verts[c.b].uv, c.t);
    for ([_][]const u32{ u, v }) |ring| for (ring) |i| {
        const t = tris[i].v;
        if (contains(t, c.a) and contains(t, c.b)) continue;
        var old: [3]Vec3 = undefined;
        var new: [3]Vec3 = undefined;
        var old_uv: [3]?Mesh.Uv = undefined;
        var new_uv: [3]?Mesh.Uv = undefined;
        for (t, tris[i].uv, &old, &new, &old_uv, &new_uv) |w, src_uv, *a, *b, *uv0, *uv1| {
            const merging = w == c.a or w == c.b;
            a.* = verts[w].p;
            b.* = if (merging) p else a.*;
            uv0.* = if (verts[w].split_uv) src_uv else verts[w].uv;
            uv1.* = if (merging) merged_uv else uv0.*;
        }
        const n0 = triNormal(old);
        const n1 = triNormal(new);
        const len = n1.len();
        if (len <= 1e-15 or n0.dot(n1) < 0.25 * n0.len() * len) return false;
        const old_area = uvArea(old_uv);
        if (@abs(old_area) > 1e-20 and old_area * uvArea(new_uv) <= 0) return false;
    };
    return true;
}

test "decimation hits a triangle budget without losing manifoldness or face metadata" {
    const gpa = std.testing.allocator;
    var source = try @import("primitives.zig").sphere(gpa, 1, 20, 12, 1);
    defer source.deinit(gpa);
    var mat = Mesh.Material.default;
    mat.name = "bright";
    try source.assignMaterial(gpa, mat, null);
    try surface.smooth(&source, 40, true);
    var reduced = try apply(gpa, &source, 1, 120, 2);
    defer reduced.deinit(gpa);
    var inv = try fm.Invariants.compute(gpa, &reduced);
    defer inv.deinit(gpa);
    try std.testing.expect(inv.isValidSolid());
    try std.testing.expectEqual(@as(usize, 1), inv.components);
    try std.testing.expectEqual(@as(usize, 120), inv.tris);
    try std.testing.expect(inv.volume > 3.5 and inv.volume < 4.3);
    for (reduced.faces.items) |f| {
        try std.testing.expectEqualStrings("bright", reduced.materials.items[f.mat_id].name);
        try std.testing.expect(f.hasTag(reduced.findTag("surface").?));
        try std.testing.expect(f.smooth.?.weighted);
    }
}

test "decimation holds the boundary of an open textured patch" {
    const gpa = std.testing.allocator;
    var source: Mesh = .empty;
    defer source.deinit(gpa);
    for (0..5) |y| for (0..5) |x| {
        _ = try source.addVert(gpa, .init(@floatFromInt(x), @floatFromInt(y), 0));
    };
    for (0..4) |y| for (0..4) |x| {
        const i: u32 = @intCast(5 * y + x);
        _ = try source.addFace(gpa, &.{ i, i + 1, i + 6, i + 5 }, 1, null);
    };
    try surface.unwrap(gpa, &source, 45, 0.02);
    var reduced = try apply(gpa, &source, 0.5, null, 2);
    defer reduced.deinit(gpa);
    var inv = try fm.Invariants.compute(gpa, &reduced);
    defer inv.deinit(gpa);
    try std.testing.expect(inv.tris < 32 and inv.consistent_winding);
    try std.testing.expectEqual(@as(usize, 16), inv.boundary_edges);
    try std.testing.expectApproxEqAbs(@as(f64, 16), inv.surface_area, 1e-10);
    for (reduced.faces.items) |f| {
        try std.testing.expect(uvArea(reduced.corner_uvs.items[f.start..][0..3].*) > 0);
    }
}
