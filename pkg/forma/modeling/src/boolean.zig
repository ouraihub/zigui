//! Solid boolean operations on closed polygon meshes.
const std = @import("std");
const mesh_mod = @import("zigui_forma_mesh");
const bsp = @import("bsp.zig");

const Allocator = std.mem.Allocator;
const Mesh = mesh_mod.Mesh;
const Vec3 = mesh_mod.Vec3;
const Material = mesh_mod.Material;

pub const Kind = enum { add, cut, intersect };
pub const Error = Mesh.Error || error{ InvalidGeometry, NonManifold };

const WeldKey = [3]i64;
const eps_floor: f64 = 1e-9;

fn operationEpsilon(a: *const Mesh, b: *const Mesh) Error!f64 {
    var bb = mesh_mod.Aabb.empty();
    for (a.verts.items) |p| {
        if (!p.isFinite()) return error.InvalidGeometry;
        bb.include(p);
    }
    for (b.verts.items) |p| {
        if (!p.isFinite()) return error.InvalidGeometry;
        bb.include(p);
    }
    if (!bb.isValid()) return error.InvalidGeometry;
    const s = bb.size();
    const d = @sqrt(s.x * s.x + s.y * s.y + s.z * s.z);
    if (!(std.math.isFinite(d) and d > eps_floor)) return error.InvalidGeometry;
    return @max(d * 1e-8, eps_floor);
}

fn validate(gpa: Allocator, mesh: *const Mesh) Error!void {
    if (mesh.faces.items.len == 0) return;
    var inv = try mesh_mod.Invariants.compute(gpa, mesh);
    defer inv.deinit(gpa);
    if (inv.nan_verts != 0 or inv.degenerate_faces != 0 or
        !std.math.isFinite(inv.signed_volume) or inv.hasNegligibleVolume())
        return error.InvalidGeometry;
    if (inv.boundary_edges != 0 or inv.non_manifold_edges != 0 or !inv.consistent_winding)
        return error.NonManifold;
}

fn metaFor(mesh: *const Mesh, face: *const Mesh.Face) bsp.Meta {
    var meta: bsp.Meta = .{ .tag_count = face.tag_count };
    for (face.tags(), 0..) |id, i| meta.tags[i] = mesh.tagName(id);
    if (mesh.materials.items.len != 0 and face.mat_id < mesh.materials.items.len)
        meta.material = mesh.materials.items[face.mat_id];
    return meta;
}

fn polygonsFromMesh(gpa: Allocator, mesh: *const Mesh) Error!std.ArrayList(bsp.Polygon) {
    var out: std.ArrayList(bsp.Polygon) = .empty;
    errdefer {
        for (out.items) |*p| bsp.polygonDeinit(gpa, p);
        out.deinit(gpa);
    }
    try out.ensureTotalCapacity(gpa, mesh.faces.items.len);
    for (0..mesh.faces.items.len) |fi| {
        const corners = mesh.faceCorners(fi);
        if (corners.len < 3) return error.InvalidGeometry;
        var points = try gpa.alloc(Vec3, corners.len);
        defer gpa.free(points);
        for (corners, 0..) |vi, i| {
            if (vi >= mesh.verts.items.len) return error.InvalidGeometry;
            points[i] = mesh.verts.items[vi];
        }
        var p = try bsp.makePolygon(gpa, points, metaFor(mesh, &mesh.faces.items[fi]));
        if (p.normal.lenSq() < 1e-24) {
            bsp.polygonDeinit(gpa, &p);
            return error.InvalidGeometry;
        }
        try out.append(gpa, p);
    }
    return out;
}

fn destroyPolygons(gpa: Allocator, list: *std.ArrayList(bsp.Polygon)) void {
    for (list.items) |*p| bsp.polygonDeinit(gpa, p);
    list.deinit(gpa);
}

fn freePolyList(gpa: Allocator, list: *std.ArrayList(bsp.Polygon)) void {
    destroyPolygons(gpa, list);
}

fn addPolygonToMesh(
    gpa: Allocator,
    out: *Mesh,
    poly: *const bsp.Polygon,
    weld_eps: f64,
    keys: *std.AutoHashMap(WeldKey, u32),
) Error!void {
    if (poly.verts.items.len < 3) return;
    var ids = try gpa.alloc(u32, poly.verts.items.len);
    defer gpa.free(ids);
    var count: usize = 0;
    for (poly.verts.items) |v| {
        const p = v.p;
        const key: WeldKey = .{
            @intFromFloat(@round(p.x / weld_eps)),
            @intFromFloat(@round(p.y / weld_eps)),
            @intFromFloat(@round(p.z / weld_eps)),
        };
        const id = if (keys.get(key)) |found| found else blk: {
            const next: u32 = @intCast(out.verts.items.len);
            _ = try out.addVert(gpa, p);
            try keys.put(key, next);
            break :blk next;
        };
        if (count == 0 or ids[count - 1] != id) {
            ids[count] = id;
            count += 1;
        }
    }
    if (count > 1 and ids[0] == ids[count - 1]) count -= 1;
    if (count < 3) return;
    var area = Vec3.zero;
    const origin = out.verts.items[ids[0]];
    for (1..count - 1) |i| area = area.add(out.verts.items[ids[i]].sub(origin).cross(out.verts.items[ids[i + 1]].sub(origin)));
    const min_area2 = weld_eps * weld_eps;
    if (area.lenSq() <= min_area2 * min_area2) return;
    const first_tag: ?Mesh.TagId = if (poly.meta.tag_count != 0)
        try out.internTag(gpa, poly.meta.tags[0])
    else
        null;
    const fi = try out.addFace(gpa, ids[0..count], 0, first_tag);
    for (poly.meta.tags[1..poly.meta.tag_count]) |name| {
        const tag = try out.internTag(gpa, name);
        try out.addFaceTag(fi, tag);
    }
    if (poly.meta.material) |mat| out.faces.items[fi].mat_id = try out.addMaterial(gpa, mat);
}

fn assemble(gpa: Allocator, polys: *std.ArrayList(bsp.Polygon), weld_eps: f64, op_id: u32) Error!Mesh {
    var out: Mesh = .empty;
    errdefer out.deinit(gpa);
    var keys = std.AutoHashMap(WeldKey, u32).init(gpa);
    defer keys.deinit();
    try out.reserve(gpa, polys.items.len * 3, polys.items.len, polys.items.len * 4);
    for (polys.items) |*p| try addPolygonToMesh(gpa, &out, p, weld_eps, &keys);
    for (out.faces.items) |*f| f.op_id = op_id;
    try stitchEdges(gpa, &out, weld_eps);
    try validate(gpa, &out);
    return out;
}

const Edge = struct {
    a: u32,
    b: u32,

    fn key(a: u32, b: u32) Edge {
        return .{ .a = @min(a, b), .b = @max(a, b) };
    }
};

const Split = struct {
    id: u32,
    t: f64,

    fn lessThan(_: void, a: Split, b: Split) bool {
        return a.t < b.t or (a.t == b.t and a.id < b.id);
    }
};

// BSP partitions neighboring polygons independently. Insert the same corner
// indices on both sides of a subdivided seam before checking manifoldness.
fn stitchEdges(gpa: Allocator, mesh: *Mesh, eps: f64) Error!void {
    var counts: std.AutoHashMapUnmanaged(Edge, u32) = .empty;
    defer counts.deinit(gpa);
    for (mesh.faces.items, 0..) |_, fi| {
        const ids = mesh.faceCorners(fi);
        for (ids, 0..) |a, i| {
            const entry = try counts.getOrPut(gpa, Edge.key(a, ids[(i + 1) % ids.len]));
            if (!entry.found_existing) entry.value_ptr.* = 0;
            entry.value_ptr.* += 1;
        }
    }
    var boundary: std.ArrayList(u32) = .empty;
    defer boundary.deinit(gpa);
    var it = counts.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.* != 1) continue;
        try boundary.appendSlice(gpa, &.{ entry.key_ptr.a, entry.key_ptr.b });
    }
    if (boundary.items.len == 0) return;
    std.mem.sortUnstable(u32, boundary.items, {}, std.sort.asc(u32));
    var n: usize = 1;
    for (boundary.items[1..]) |id| {
        if (id == boundary.items[n - 1]) continue;
        boundary.items[n] = id;
        n += 1;
    }
    var corners = try std.ArrayList(u32).initCapacity(gpa, mesh.corners.items.len);
    errdefer corners.deinit(gpa);
    var splits: std.ArrayList(Split) = .empty;
    defer splits.deinit(gpa);
    const verts = mesh.verts.items;
    for (mesh.faces.items, 0..) |*face, fi| {
        const ids = mesh.faceCorners(fi);
        const start = corners.items.len;
        for (ids, 0..) |a, i| {
            try corners.append(gpa, a);
            const b = ids[(i + 1) % ids.len];
            if (counts.get(Edge.key(a, b)).? != 1) continue;
            const edge = verts[b].sub(verts[a]);
            const len_sq = edge.lenSq();
            if (len_sq <= eps * eps) continue;
            const end_tol = eps / @sqrt(len_sq);
            splits.clearRetainingCapacity();
            for (boundary.items[0..n]) |id| {
                if (id == a or id == b) continue;
                const d = verts[id].sub(verts[a]);
                const t = d.dot(edge) / len_sq;
                if (t <= end_tol or t >= 1 - end_tol) continue;
                if (d.sub(edge.scale(t)).lenSq() > eps * eps) continue;
                try splits.append(gpa, .{ .id = id, .t = t });
            }
            std.mem.sortUnstable(Split, splits.items, {}, Split.lessThan);
            for (splits.items) |split| try corners.append(gpa, split.id);
        }
        if (corners.items.len > std.math.maxInt(u32)) return error.MeshTooLarge;
        face.start = @intCast(start);
        face.len = @intCast(corners.items.len - start);
    }
    mesh.corners.deinit(gpa);
    mesh.corners = corners;
}

fn nodeFromPolys(gpa: Allocator, polys: *std.ArrayList(bsp.Polygon), eps: f64) Error!*bsp.Node {
    const node = try bsp.makeNode(gpa, eps);
    errdefer bsp.destroyNode(node);
    try bsp.build(node, polys);
    return node;
}

fn emptyResult(gpa: Allocator) Mesh {
    _ = gpa;
    return Mesh.empty;
}

pub fn apply(gpa: Allocator, a: *const Mesh, b: *const Mesh, kind: Kind, op_id: u32) Error!Mesh {
    const a_empty = a.faces.items.len == 0;
    const b_empty = b.faces.items.len == 0;
    if (a_empty or b_empty) {
        return switch (kind) {
            .add => if (a_empty) try b.clone(gpa) else try a.clone(gpa),
            .cut => if (a_empty) emptyResult(gpa) else try a.clone(gpa),
            .intersect => emptyResult(gpa),
        };
    }
    try validate(gpa, a);
    try validate(gpa, b);
    const eps = try operationEpsilon(a, b);
    var pa = try polygonsFromMesh(gpa, a);
    errdefer freePolyList(gpa, &pa);
    var pb = try polygonsFromMesh(gpa, b);
    errdefer freePolyList(gpa, &pb);
    const na = try nodeFromPolys(gpa, &pa, eps);
    defer bsp.destroyNode(na);
    const nb = try nodeFromPolys(gpa, &pb, eps);
    defer bsp.destroyNode(nb);
    switch (kind) {
        .add => {
            try bsp.clipTo(na, nb);
            try bsp.clipTo(nb, na);
            bsp.invert(nb);
            try bsp.clipTo(nb, na);
            bsp.invert(nb);
            var rest = try bsp.takeAll(nb);
            try bsp.build(na, &rest);
            rest.deinit(gpa);
        },
        .cut => {
            bsp.invert(na);
            try bsp.clipTo(na, nb);
            try bsp.clipTo(nb, na);
            bsp.invert(nb);
            try bsp.clipTo(nb, na);
            bsp.invert(nb);
            var rest = try bsp.takeAll(nb);
            try bsp.build(na, &rest);
            rest.deinit(gpa);
            bsp.invert(na);
        },
        .intersect => {
            bsp.invert(na);
            try bsp.clipTo(nb, na);
            bsp.invert(nb);
            try bsp.clipTo(na, nb);
            try bsp.clipTo(nb, na);
            var rest = try bsp.takeAll(nb);
            try bsp.build(na, &rest);
            rest.deinit(gpa);
            bsp.invert(na);
        },
    }
    var result = try bsp.takeAll(na);
    defer freePolyList(gpa, &result);
    return assemble(gpa, &result, eps, op_id);
}
