const std = @import("std");
const common = @import("common.zig");
const dsu = common.forma_mesh.components;
const Allocator = common.Allocator;
const Vec3 = common.Vec3;
const Tri = common.Tri;

const HalfEdge = struct {
    from: u32,
    to: u32,
    opposite: ?usize = null,
};

pub fn validate(
    gpa: Allocator,
    verts: []const Vec3,
    tris: []const Tri,
    comptime invalid: common.Error,
    single_shell: bool,
) common.Error!void {
    if (tris.len < 4) return invalid;
    if (tris.len > @min(std.math.maxInt(u32), std.math.maxInt(usize) / 3))
        return error.OutputTooLarge;
    const edges = try gpa.alloc(HalfEdge, tris.len * 3);
    defer gpa.free(edges);
    var edge_map: std.AutoHashMap(u64, usize) = .init(gpa);
    defer edge_map.deinit();
    const face_parent = try gpa.alloc(u32, tris.len);
    defer gpa.free(face_parent);
    for (face_parent, 0..) |*p, i| p.* = @intCast(i);
    for (tris, 0..) |t, i| for (t, 0..) |u, j| {
        const idx = i * 3 + j;
        const v = t[(j + 1) % 3];
        if (u == v) return invalid;
        edges[idx] = .{ .from = u, .to = v };
        const key = (@as(u64, @min(u, v)) << 32) | @max(u, v);
        const entry = try edge_map.getOrPut(key);
        if (!entry.found_existing) {
            entry.value_ptr.* = idx;
        } else {
            const first = entry.value_ptr.*;
            if (edges[first].opposite != null or edges[first].from != v) return invalid;
            edges[first].opposite = idx;
            edges[idx].opposite = first;
            dsu.dsuUnion(face_parent, @intCast(i), @intCast(first / 3));
        }
    };
    const incidence = try gpa.alloc(usize, verts.len);
    defer gpa.free(incidence);
    @memset(incidence, 0);
    for (edges) |e| {
        if (e.opposite == null) return invalid;
        incidence[e.from] += 1;
    }
    // Every vertex must have one cyclic fan, not multiple disconnected pinched fans.
    for (edges, 0..) |e, start| {
        if (incidence[e.from] == 0) continue;
        const expected = incidence[e.from];
        var cursor = start;
        var count: usize = 0;
        while (true) {
            const opposite = edges[cursor].opposite.?;
            cursor = opposite / 3 * 3 + (opposite % 3 + 1) % 3;
            count += 1;
            if (cursor == start) break;
        }
        if (count != expected) return invalid;
        incidence[e.from] = 0;
    }
    if (single_shell) {
        const root = dsu.dsuFind(face_parent, 0);
        for (1..tris.len) |i| if (dsu.dsuFind(face_parent, @intCast(i)) != root) return invalid;
    }
    // Translate each component to a local origin before accumulating signed volume.
    const volumes = try gpa.alloc(f64, tris.len);
    defer gpa.free(volumes);
    @memset(volumes, 0);
    for (tris, 0..) |t, i| {
        const root = dsu.dsuFind(face_parent, @intCast(i));
        const origin = verts[tris[root][0]];
        const a = verts[t[0]].sub(origin);
        const b = verts[t[1]].sub(origin);
        const c = verts[t[2]].sub(origin);
        volumes[root] += a.dot(b.cross(c));
    }
    for (volumes, 0..) |volume, i| {
        if (face_parent[i] == i and (!std.math.isFinite(volume) or volume <= 0)) return invalid;
    }
}
