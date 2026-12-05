//! Mesh shell partitioning and overlap checks.

const std = @import("std");
const math = @import("math.zig");
const Mesh = @import("Mesh.zig");
const Triangulator = @import("Triangulator.zig");
const intersections = @import("intersections.zig");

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

/// Shells overlap if boundaries touch/cross, or if nesting contradicts winding.
pub const ShellOverlap = enum { none, overlap };

const EdgeFace = struct {
    key: u64,
    face: u32,

    fn lessThan(_: void, a: EdgeFace, b: EdgeFace) bool {
        return a.key < b.key;
    }
};

/// Check a finite, closed mesh for overlapping shells, including invalid containment.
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
    const face_groups = try gpa.alloc(u32, nf);
    defer gpa.free(face_groups);
    for (0..nf) |fi| {
        const r = dsuFind(parent, @intCast(fi));
        if (cid_of[r] == std.math.maxInt(u32)) {
            cid_of[r] = @intCast(nc);
            boxes[nc] = math.Aabb.empty();
            nc += 1;
        }
        face_groups[fi] = cid_of[r];
        for (mesh.faceCorners(fi)) |vi| {
            boxes[cid_of[r]].include(mesh.verts.items[vi]);
        }
    }
    if (nc <= 1) return .none;

    for (0..nc) |a| {
        for (a + 1..nc) |b| {
            if (boxes[a].overlaps(boxes[b], 0))
                return checkContact(gpa, mesh, face_groups, boxes[0..nc]);
        }
    }
    return .none;
}

const Shell = struct {
    sample: math.Vec3 = .zero,
    volume6: f64 = 0,
    seen: bool = false,
};

fn checkContact(
    gpa: Allocator,
    mesh: *const Mesh,
    face_groups: []const u32,
    boxes: []const math.Aabb,
) Allocator.Error!ShellOverlap {
    var tri: Triangulator = .empty;
    defer tri.deinit(gpa);
    var triangles: std.ArrayList(Triangulator.Tri) = .empty;
    defer triangles.deinit(gpa);
    var groups: std.ArrayList(u32) = .empty;
    defer groups.deinit(gpa);
    const shells = try gpa.alloc(Shell, boxes.len);
    defer gpa.free(shells);
    @memset(shells, .{});
    const verts = mesh.verts.items;
    for (face_groups, 0..) |group, fi| {
        const info = &shells[group];
        const origin = boxes[group].min;
        for (try tri.run(gpa, mesh, fi)) |t| {
            const a = verts[t[0]];
            const b = verts[t[1]];
            const c = verts[t[2]];
            if (b.sub(a).cross(c.sub(a)).lenSq() == 0) continue;
            if (!info.seen) info.sample = a;
            info.seen = true;
            info.volume6 += a.sub(origin).dot(b.sub(origin).cross(c.sub(origin)));
            try triangles.append(gpa, t);
            try groups.append(gpa, group);
        }
    }
    const touching = intersections.intersects(gpa, verts, triangles.items, groups.items) catch |err|
        switch (err) {
            error.InvalidGeometry => return .overlap,
            error.OutOfMemory => return error.OutOfMemory,
        };
    if (touching) return .overlap;
    const angles = try gpa.alloc(f64, shells.len);
    defer gpa.free(angles);
    for (shells, 0..) |shell, i| {
        if (!shell.seen or !std.math.isFinite(shell.volume6) or shell.volume6 == 0) return .overlap;
        @memset(angles, 0);
        const sample_box: math.Aabb = .{ .min = shell.sample, .max = shell.sample };
        for (triangles.items, groups.items) |t, group| {
            if (group == i or !boxes[group].overlaps(sample_box, 0)) continue;
            angles[group] += solidAngle(shell.sample, verts[t[0]], verts[t[1]], verts[t[2]]);
        }
        var depth: usize = 0;
        for (angles) |angle| depth += @intFromBool(@abs(angle) > 2 * std.math.pi);
        if ((shell.volume6 > 0) != (depth % 2 == 0)) return .overlap;
    }
    return .none;
}

fn solidAngle(p: math.Vec3, a: math.Vec3, b: math.Vec3, c: math.Vec3) f64 {
    const u = a.sub(p).normalized();
    const v = b.sub(p).normalized();
    const w = c.sub(p).normalized();
    return 2 * std.math.atan2(u.dot(v.cross(w)), 1 + u.dot(v) + v.dot(w) + w.dot(u));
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
    try std.testing.expectEqual(ShellOverlap.overlap, try shellOverlap(gpa, &m));
}

test "containment requires a cavity shell with inward winding" {
    const gpa = std.testing.allocator;
    var exterior: Mesh = .empty;
    defer exterior.deinit(gpa);
    var interior: Mesh = .empty;
    defer interior.deinit(gpa);
    try fixtures.addBox(&exterior, gpa, .init(-1, -1, -1), .init(1, 1, 1), "outer");
    try fixtures.addBox(&interior, gpa, .init(-0.5, -0.5, -0.5), .init(0.5, 0.5, 0.5), "inner");
    var overlapping = try exterior.clone(gpa);
    defer overlapping.deinit(gpa);
    try overlapping.appendMesh(gpa, &interior);
    try std.testing.expectEqual(ShellOverlap.overlap, try shellOverlap(gpa, &overlapping));
    interior.flipWinding();
    try exterior.appendMesh(gpa, &interior);
    try std.testing.expectEqual(ShellOverlap.none, try shellOverlap(gpa, &exterior));
}
