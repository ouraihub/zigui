//! 按共享边把面分成连通壳，判断壳之间是否可能重叠。

const std = @import("std");
const math = @import("math.zig");
const Mesh = @import("Mesh.zig");

const Allocator = std.mem.Allocator;

/// 并查集查根，带路径减半。
pub fn dsuFind(parent: []u32, start: u32) u32 {
    var x = start;
    while (parent[x] != x) {
        parent[x] = parent[parent[x]];
        x = parent[x];
    }
    return x;
}

pub fn dsuUnion(parent: []u32, a: u32, b: u32) void {
    const ra = dsuFind(parent, a);
    const rb = dsuFind(parent, b);
    if (ra != rb) parent[rb] = ra;
}

pub const ShellOverlap = enum {
    /// 少于两个壳，或任意两个壳的包围盒都不相交。
    none,
    /// 至少一对壳的包围盒相交；是否真的相交要做三角形级判断。
    boxes_overlap,
};

const EdgeFace = struct {
    key: u64,
    face: u32,

    fn lessThan(_: void, a: EdgeFace, b: EdgeFace) bool {
        return a.key < b.key;
    }
};

/// 包围盒预检。容差为整体包围盒最大边长的 1e-6 倍。
pub fn shellOverlap(gpa: Allocator, mesh: *const Mesh) Allocator.Error!ShellOverlap {
    const nf = mesh.faces.items.len;
    if (nf < 2) return .none;

    var edges: std.ArrayList(EdgeFace) = try .initCapacity(gpa, mesh.corners.items.len);
    defer edges.deinit(gpa);
    for (0..nf) |fi| {
        const fv = mesh.faceCorners(fi);
        for (fv, 0..) |u, i| {
            const v = fv[(i + 1) % fv.len];
            if (u == v) continue;
            const key = (@as(u64, @min(u, v)) << 32) | @max(u, v);
            edges.appendAssumeCapacity(.{ .key = key, .face = @intCast(fi) });
        }
    }
    std.sort.pdq(EdgeFace, edges.items, {}, EdgeFace.lessThan);

    const parent = try gpa.alloc(u32, nf);
    defer gpa.free(parent);
    for (parent, 0..) |*p, i| p.* = @intCast(i);
    const e = edges.items;
    var i: usize = 0;
    while (i < e.len) {
        var j = i + 1;
        while (j < e.len and e[j].key == e[i].key) : (j += 1) {
            dsuUnion(parent, e[i].face, e[j].face);
        }
        i = j;
    }

    const cid_of = try gpa.alloc(u32, nf);
    defer gpa.free(cid_of);
    @memset(cid_of, std.math.maxInt(u32));
    const boxes = try gpa.alloc(math.Aabb, nf);
    defer gpa.free(boxes);
    var nc: usize = 0;
    var global = math.Aabb.empty();
    for (0..nf) |fi| {
        const r = dsuFind(parent, @intCast(fi));
        if (cid_of[r] == std.math.maxInt(u32)) {
            cid_of[r] = @intCast(nc);
            boxes[nc] = math.Aabb.empty();
            nc += 1;
        }
        for (mesh.faceCorners(fi)) |vi| {
            boxes[cid_of[r]].include(mesh.verts.items[vi]);
            global.include(mesh.verts.items[vi]);
        }
    }
    if (nc <= 1) return .none;

    const s = global.size();
    const eps = 1e-6 * @max(@max(s.x, s.y), @max(s.z, 1e-9));
    for (0..nc) |a| {
        for (a + 1..nc) |b| if (boxes[a].overlaps(boxes[b], eps)) return .boxes_overlap;
    }
    return .none;
}

const fixtures = @import("fixtures.zig");

test "separate boxes are disjoint shells, touching boxes overlap" {
    const gpa = std.testing.allocator;
    var m: Mesh = .empty;
    defer m.deinit(gpa);
    try fixtures.addBox(&m, gpa, .init(0, 0, 0), .init(1, 1, 1), "a");
    try std.testing.expectEqual(ShellOverlap.none, try shellOverlap(gpa, &m));
    try fixtures.addBox(&m, gpa, .init(2, 0, 0), .init(3, 1, 1), "b");
    try std.testing.expectEqual(ShellOverlap.none, try shellOverlap(gpa, &m));
    try fixtures.addBox(&m, gpa, .init(0.5, 0.5, 0.5), .init(2.5, 2, 2), "c");
    try std.testing.expectEqual(ShellOverlap.boxes_overlap, try shellOverlap(gpa, &m));
}
