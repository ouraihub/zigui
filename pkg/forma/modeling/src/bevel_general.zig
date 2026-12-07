//! Local bevel strips for nonconvex solids, where global half-space cuts are invalid.
const std = @import("std");
const fm = @import("zigui_forma_mesh");
const hull = @import("shell_hull.zig");
const Allocator = std.mem.Allocator;
const Mesh = fm.Mesh;
const Vec3 = fm.Vec3;
const Error = hull.Error || error{NoMatchingEdges};
const missing = std.math.maxInt(u32);
const max_samples = 9;

const Half = struct {
    a: u32,
    b: u32,
    face: usize,
    corner: usize,

    fn lessThan(_: void, a: Half, b: Half) bool {
        return hull.edgeKey(a.a, a.b) < hull.edgeKey(b.a, b.b);
    }
};

const End = struct {
    // A plane through the source vertex, or a taper to it if no miter is available.
    miter: ?Vec3 = null,
    mate: ?usize = null,
    reverse: bool = false,
    ids: [max_samples]u32 = undefined,
};

const Edge = struct {
    selected: bool,
    flat: bool,
    ends: [2]End = @splat(.{}),

    fn end(half: Half, vertex: u32) usize {
        return if (half.a == vertex) 0 else 1;
    }
};

const Fan = struct {
    count: usize = 0,
    edges: [3]usize = undefined,
    cap: ?usize = null,

    fn add(self: *Fan, edge: usize) void {
        if (self.count < self.edges.len) self.edges[self.count] = edge;
        self.count += 1;
    }
};

pub fn apply(gpa: Allocator, mesh: *const Mesh, selection: anytype, width: f64, steps: usize, op_id: u32) Error!Mesh {
    // Shape.init already checked topology and winding before declining the solid.
    const eps = @max(selection.bb.size().len() * 2e-10, 1e-12);
    if (width <= 4 * eps) return error.ImpossibleOffset;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const scratch = arena.allocator();
    const verts = mesh.verts.items;
    const normals = try scratch.alloc(Vec3, mesh.faces.items.len);
    const halves = try scratch.alloc(Half, mesh.corners.items.len);
    for (mesh.faces.items, normals, 0..) |face, *normal, fi| {
        const corners = mesh.faceCorners(fi);
        const area = mesh.faceAreaVector(fi);
        const len = area.len();
        if (len == 0 or !std.math.isFinite(len)) return error.InvalidSolid;
        normal.* = area.div(len);
        for (corners, 0..) |a, i| {
            const b = corners[(i + 1) % corners.len];
            if (verts[b].sub(verts[a]).len() <= eps) return error.InvalidSolid;
            if (@abs(normal.dot(verts[a].sub(verts[corners[0]]))) > eps) return error.UnsupportedGeometry;
            halves[face.start + i] = .{ .a = a, .b = b, .face = fi, .corner = face.start + i };
        }
    }
    std.mem.sortUnstable(Half, halves, {}, Half.lessThan);
    if (halves.len % 2 != 0) return error.InvalidSolid;
    const edges = try scratch.alloc(Edge, halves.len / 2);
    const fans = try scratch.alloc(Fan, verts.len);
    @memset(fans, .{});
    const links = try scratch.alloc(usize, halves.len);
    var selected = false;
    for (edges, 0..) |*edge, i| {
        const a, const b = halves[2 * i ..][0..2].*;
        if (a.a != b.b or a.b != b.a) return error.InvalidSolid;
        const cosine = std.math.clamp(normals[a.face].dot(normals[b.face]), -1, 1);
        edge.* = .{ .selected = selection.matches(verts[a.a], verts[a.b], cosine, eps), .flat = cosine >= 1 - 1e-12 };
        selected = selected or edge.selected;
        fans[a.a].add(i);
        fans[a.b].add(i);
        links[a.corner] = 2 * i;
        links[b.corner] = 2 * i + 1;
    }
    if (!selected) return error.NoMatchingEdges;
    try checkFans(scratch, mesh, halves, links, fans);
    for (fans, 0..) |*fan, v| planMiter(edges, halves, normals, verts, fan, @intCast(v));

    var out = try mesh.cloneTables(gpa);
    errdefer out.deinit(gpa);
    const tag = try out.internTag(gpa, "bevel");
    const original = try scratch.alloc(u32, verts.len);
    @memset(original, missing);
    // Emit only selected edges. A strip is bounded by its two tangent lines;
    // endpoint fans close terminated strips without displacing unselected edges.
    for (edges, 0..) |*edge, ei| {
        if (!edge.selected) continue;
        const a, const b = halves[2 * ei ..][0..2].*;
        const pa = verts[a.a];
        const pb = verts[a.b];
        const length = pb.sub(pa).len();
        const dir = pb.sub(pa).div(length);
        const profile = arc(normals[a.face], normals[b.face], dir, width, steps) orelse return error.UnsupportedGeometry;
        const run_a = if (edge.ends[0].miter == null) width * @max(taper(mesh, a, true, normals[a.face]), taper(mesh, b, false, normals[b.face])) else 0;
        const run_b = if (edge.ends[1].miter == null) width * @max(taper(mesh, a, false, normals[a.face]), taper(mesh, b, true, normals[b.face])) else 0;
        for (profile[0 .. steps + 1], 0..) |sample, j| {
            var positions: [2]f64 = .{ run_a, -run_b };
            for (&edge.ends, [2]u32{ a.a, a.b }, &positions) |*end, v, *along| {
                if (end.miter) |n| along.* = -n.dot(sample) / n.dot(dir);
                const p = verts[v].add(sample.add(dir.scale(along.*)));
                if (!p.isFinite()) return error.ImpossibleOffset;
                end.ids[j] = if (end.mate != null and end.mate.? < ei) blk: {
                    const mate = end.mate.?;
                    const side = Edge.end(halves[2 * mate], v);
                    const id = edges[mate].ends[side].ids[if (end.reverse) steps - j else j];
                    if (out.verts.items[id].sub(p).len() > eps) return error.ImpossibleOffset;
                    break :blk id;
                } else try out.addVert(gpa, p);
            }
            if (length + positions[1] - positions[0] <= eps) return error.ImpossibleOffset;
        }
        const ab = edge.ends[0].ids;
        const ba = edge.ends[1].ids;
        for (0..steps) |j| {
            _ = try out.addFace(gpa, &.{ ab[j], ab[j + 1], ba[j + 1], ba[j] }, op_id, tag);
            if (edge.ends[0].miter == null) {
                const v = try originalVert(gpa, &out, original, verts, a.a);
                _ = try out.addFace(gpa, &.{ v, ab[j + 1], ab[j] }, op_id, tag);
            }
            if (edge.ends[1].miter == null) {
                const v = try originalVert(gpa, &out, original, verts, a.b);
                _ = try out.addFace(gpa, &.{ v, ba[j], ba[j + 1] }, op_id, tag);
            }
        }
    }

    var ring: std.ArrayList(u32) = .empty;
    for (mesh.faces.items, 0..) |face, fi| {
        ring.clearRetainingCapacity();
        const corners = mesh.faceCorners(fi);
        for (corners, 0..) |v, j| {
            const prev = links[face.start + (j + corners.len - 1) % corners.len];
            const next = links[face.start + j];
            const before = &edges[prev / 2];
            const after = &edges[next / 2];
            const incoming = &before.ends[1 - prev % 2];
            const outgoing = &after.ends[next % 2];
            if (before.selected) try appendCorner(scratch, &ring, incoming.ids[if (prev % 2 == 0) 0 else steps]);
            if (!before.selected and !after.selected) {
                if (fans[v].cap) |ei| {
                    const side = Edge.end(halves[2 * ei], v);
                    for (0..steps + 1) |k| try appendCorner(scratch, &ring, edges[ei].ends[side].ids[if (side == 0) steps - k else k]);
                } else try appendCorner(scratch, &ring, try originalVert(gpa, &out, original, verts, v));
            } else if ((before.selected and incoming.miter == null) or (after.selected and outgoing.miter == null)) {
                try appendCorner(scratch, &ring, try originalVert(gpa, &out, original, verts, v));
            }
            if (after.selected) try appendCorner(scratch, &ring, outgoing.ids[if (next % 2 == 0) 0 else steps]);
        }
        if (ring.items.len < 3) return error.ImpossibleOffset;
        const idx = try out.addFace(gpa, ring.items, op_id, null);
        out.faces.items[idx].tag_ids = face.tag_ids;
        out.faces.items[idx].tag_count = face.tag_count;
        out.faces.items[idx].lineage = face.lineage;
        out.faces.items[idx].mat_id = face.mat_id;
        out.faces.items[idx].smooth = face.smooth;
        if (out.faceAreaVector(idx).dot(normals[fi]) <= 0) return error.ImpossibleOffset;
    }
    try checkEmbedded(scratch, &out, eps);
    var inv = try fm.Invariants.compute(gpa, &out);
    defer inv.deinit(gpa);
    if (!inv.isValidSolid() or inv.degenerate_faces != 0 or inv.components != 1) return error.ImpossibleOffset;
    return out;
}

fn originalVert(gpa: Allocator, out: *Mesh, original: []u32, verts: []const Vec3, v: u32) Error!u32 {
    if (original[v] == missing) original[v] = try out.addVert(gpa, verts[v]);
    return original[v];
}

fn appendCorner(gpa: Allocator, ring: *std.ArrayList(u32), id: u32) Allocator.Error!void {
    if (ring.items.len == 0 or ring.items[ring.items.len - 1] != id) try ring.append(gpa, id);
}

// Edge-manifoldness does not exclude two disconnected fans touching at a vertex.
fn checkFans(gpa: Allocator, mesh: *const Mesh, halves: []const Half, links: []const usize, fans: []const Fan) Error!void {
    const visited = try gpa.alloc(bool, fans.len);
    @memset(visited, false);
    for (halves, 0..) |first, i| {
        if (visited[first.a]) continue;
        visited[first.a] = true;
        var h = i;
        for (0..fans[first.a].count) |step| {
            const twin = halves[h ^ 1];
            const face = mesh.faces.items[twin.face];
            h = links[face.start + (twin.corner - face.start + 1) % face.len];
            if ((h == i) != (step + 1 == fans[first.a].count)) return error.InvalidSolid;
        }
    }
}

fn dirAt(h: Half, verts: []const Vec3, v: u32) Vec3 {
    return verts[if (h.a == v) h.b else h.a].sub(verts[v]).normalized();
}

fn planMiter(edges: []Edge, halves: []const Half, normals: []const Vec3, verts: []const Vec3, fan: *Fan, v: u32) void {
    if (fan.count != 3) return;
    var chosen: [3]usize = undefined;
    var count: usize = 0;
    var unselected: usize = undefined;
    for (fan.edges) |ei| {
        if (edges[ei].flat) return;
        if (edges[ei].selected) {
            chosen[count] = ei;
            count += 1;
        } else unselected = ei;
    }
    switch (count) {
        1 => {
            const i = chosen[0];
            const a, const b = halves[2 * i ..][0..2].*;
            const c, const d = halves[2 * unselected ..][0..2].*;
            const normal = normals[if (c.face == a.face or c.face == b.face) d.face else c.face];
            if (@abs(normal.dot(dirAt(a, verts, v))) <= 1e-8) return;
            edges[i].ends[Edge.end(a, v)].miter = normal;
            fan.cap = i;
        },
        2 => {
            // Equal-angle strips meet on the mirror plane of their two outer faces.
            const i, const j = chosen[0..2].*;
            const a = halves[2 * i ..][0..2];
            const b = halves[2 * j ..][0..2];
            const side_a: usize = if (a[0].face == b[0].face or a[0].face == b[1].face) 0 else 1;
            const side_b: usize = if (a[side_a].face == b[0].face) 0 else 1;
            if (a[side_a].face != b[side_b].face) return;
            const shared = normals[a[side_a].face];
            const other_a = normals[a[1 - side_a].face];
            const other_b = normals[b[1 - side_b].face];
            const normal = other_a.sub(other_b).normalized();
            if (@abs(normal.dot(shared)) > 1e-12 or @abs(normal.dot(dirAt(a[0], verts, v))) <= 1e-8 or
                @abs(normal.dot(dirAt(b[0], verts, v))) <= 1e-8) return;
            edges[i].ends[Edge.end(a[0], v)] = .{ .miter = normal, .mate = j, .reverse = side_a != side_b };
            edges[j].ends[Edge.end(b[0], v)] = .{ .miter = normal, .mate = i, .reverse = side_a != side_b };
        },
        else => {},
    }
}

// Keep the taper shallower than the bisector on acute source-face corners.
fn taper(mesh: *const Mesh, h: Half, start: bool, normal: Vec3) f64 {
    const face = mesh.faces.items[h.face];
    const ring = mesh.faceCorners(h.face);
    const i = (h.corner - face.start + @as(usize, @intFromBool(!start))) % ring.len;
    const verts = mesh.verts.items;
    const origin = verts[ring[i]];
    const prev = verts[ring[(i + ring.len - 1) % ring.len]].sub(origin).normalized();
    const next = verts[ring[(i + 1) % ring.len]].sub(origin).normalized();
    const sin = normal.dot(next.cross(prev));
    return if (sin > 0) @max(1.5, 1.1 * sin / (1 - next.dot(prev))) else 1.5;
}

fn arc(n: Vec3, m: Vec3, dir: Vec3, width: f64, steps: usize) ?[max_samples]Vec3 {
    const cosine = std.math.clamp(n.dot(m), -1, 1);
    const cross = n.cross(m);
    const sine = cross.len();
    if (sine <= 1e-12) return null;
    const angle = std.math.acos(cosine);
    const tangent = m.sub(n.scale(cosine)).div(sine);
    const radius = (if (cross.dot(dir) > 0) width else -width) / @tan(angle * 0.5);
    var samples: [max_samples]Vec3 = undefined;
    samples[0] = n.cross(dir).scale(width);
    samples[steps] = dir.cross(m).scale(width);
    for (1..steps) |j| {
        const t = angle * @as(f64, @floatFromInt(j)) / @as(f64, @floatFromInt(steps));
        const s = @sin(t * 0.5);
        samples[j] = samples[0].add(tangent.scale(radius * @sin(t))).sub(n.scale(2 * radius * s * s));
    }
    return samples;
}

const Triangle = struct {
    ids: fm.Triangulator.Tri,
    normal: Vec3,
    bb: fm.Aabb,

    fn lessThan(_: void, a: Triangle, b: Triangle) bool {
        return a.bb.min.x < b.bb.min.x;
    }
};

fn checkEmbedded(gpa: Allocator, mesh: *const Mesh, eps: f64) Error!void {
    const verts = mesh.verts.items;
    var triangulator: fm.Triangulator = .empty;
    defer triangulator.deinit(gpa);
    var tris: std.ArrayList(Triangle) = .empty;
    defer tris.deinit(gpa);
    for (mesh.faces.items, 0..) |face, fi| {
        const area = mesh.faceAreaVector(fi);
        const cells = try triangulator.run(gpa, mesh, fi);
        if (cells.len != face.len - 2) return error.ImpossibleOffset;
        for (cells) |ids| {
            const p, const q, const r = .{ verts[ids[0]], verts[ids[1]], verts[ids[2]] };
            const n = q.sub(p).cross(r.sub(p));
            const len = n.len();
            if (len <= eps * @max(q.sub(p).len(), r.sub(p).len()) or n.dot(area) <= 0) return error.ImpossibleOffset;
            try tris.append(gpa, .{ .ids = ids, .normal = n.div(len), .bb = .{ .min = p.min(q).min(r), .max = p.max(q).max(r) } });
        }
    }
    // ponytail: sweep on X, with AABB rejection; a BVH is only needed for large meshes.
    std.mem.sortUnstable(Triangle, tris.items, {}, Triangle.lessThan);
    for (tris.items, 0..) |a, i| for (tris.items[i + 1 ..]) |b| {
        if (b.bb.min.x > a.bb.max.x + eps) break;
        if (!a.bb.overlaps(b.bb, eps)) continue;
        const shared = for (a.ids) |id| {
            if (std.mem.findScalar(u32, &b.ids, id) == null) break false;
        } else true;
        if (shared) return error.ImpossibleOffset;
        for (0..3) |j| {
            if (edgeHits(verts, a.ids[j], a.ids[(j + 1) % 3], b, eps) or
                edgeHits(verts, b.ids[j], b.ids[(j + 1) % 3], a, eps)) return error.ImpossibleOffset;
        }
    };
}

// Intersect the segment with the triangle plane, then clip that interval to its
// three half-planes. Only contacts at shared indexed corners/edges are legal.
fn edgeHits(verts: []const Vec3, a: u32, b: u32, tri: Triangle, eps: f64) bool {
    const shared_a = std.mem.findScalar(u32, &tri.ids, a) != null;
    const shared_b = std.mem.findScalar(u32, &tri.ids, b) != null;
    if (shared_a and shared_b) return false;
    const p = verts[a];
    const q = verts[b];
    const origin = verts[tri.ids[0]];
    const dp = snap(tri.normal.dot(p.sub(origin)), eps);
    const dq = snap(tri.normal.dot(q.sub(origin)), eps);
    if ((dp > 0 and dq > 0) or (dp < 0 and dq < 0)) return false;
    var lo: f64 = if (dp != dq) std.math.clamp(dp / (dp - dq), 0, 1) else 0;
    var hi: f64 = if (dp != dq) lo else 1;
    for (tri.ids, 0..) |id, i| {
        const x = verts[id];
        const edge = verts[tri.ids[(i + 1) % 3]].sub(x).normalized();
        const inward = tri.normal.cross(edge);
        const fp = snap(inward.dot(p.sub(x)), eps);
        const fq = snap(inward.dot(q.sub(x)), eps);
        if (fp < 0 and fq < 0) return false;
        if (fp < 0) lo = @max(lo, fp / (fp - fq));
        if (fq < 0) hi = @min(hi, fp / (fp - fq));
    }
    const len = q.sub(p).len();
    if (lo > hi + eps / len) return false;
    return !((shared_a and hi * len <= eps) or (shared_b and (1 - lo) * len <= eps));
}

fn snap(d: f64, eps: f64) f64 {
    return if (@abs(d) <= eps) 0 else d;
}
