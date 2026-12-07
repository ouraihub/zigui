//! Semantic face selection, patch extrusion, per-face inset, and Catmull–Clark subdivision.
const std = @import("std");
const fm = @import("zigui_forma_mesh");
const Mesh = fm.Mesh;
const Vec3 = fm.Vec3;
const Allocator = std.mem.Allocator;
const Axis = @import("placement.zig").Axis;
const edgeKey = @import("shell_hull.zig").edgeKey;

pub const Error = Mesh.Error || error{ NoSelectedFaces, ZeroExtrusionNormal, InvalidValue };

pub const Selector = union(enum) {
    const Direction = struct { axis: Axis, positive: bool };
    const Comparison = struct { axis: Axis, greater: bool, value: f64 };

    all,
    facing: Direction,
    sides,
    extremum: Direction,
    coordinate: Comparison,
    tag: []const u8,

    /// Named directions are case-insensitive. Tag names and predicate prefixes are case-sensitive.
    pub fn parse(raw: []const u8) error{InvalidValue}!Selector {
        const text = std.mem.trim(u8, raw, " \t\r\n\x0b\x0c");
        const eq = std.ascii.eqlIgnoreCase;
        if (eq(text, "all") or eq(text, "*")) return .all;
        if (eq(text, "sides") or eq(text, "side")) return .sides;
        if (eq(text, "top") or eq(text, "+z")) return .{ .facing = .{ .axis = .z, .positive = true } };
        if (eq(text, "bottom") or eq(text, "bot") or eq(text, "-z")) return .{ .facing = .{ .axis = .z, .positive = false } };
        if (eq(text, "front") or eq(text, "-y")) return .{ .facing = .{ .axis = .y, .positive = false } };
        if (eq(text, "back") or eq(text, "+y")) return .{ .facing = .{ .axis = .y, .positive = true } };
        if (eq(text, "left") or eq(text, "-x")) return .{ .facing = .{ .axis = .x, .positive = false } };
        if (eq(text, "right") or eq(text, "+x")) return .{ .facing = .{ .axis = .x, .positive = true } };
        if (text.len == 5 and (eq(text[0..4], "max_") or eq(text[0..4], "min_"))) {
            if (parseAxis(std.ascii.toLower(text[4]))) |axis|
                return .{ .extremum = .{ .axis = axis, .positive = std.ascii.toLower(text[1]) == 'a' } };
        }
        if (std.mem.startsWith(u8, text, "tag:")) return .{ .tag = text[4..] };
        if (text.len >= 2 and (text[1] == '>' or text[1] == '<')) {
            if (parseAxis(text[0])) |axis| {
                const number = std.mem.trim(u8, text[2..], " \t\r\n\x0b\x0c");
                return .{ .coordinate = .{
                    .axis = axis,
                    .greater = text[1] == '>',
                    .value = std.fmt.parseFloat(f64, number) catch return error.InvalidValue,
                } };
            }
        }
        return .{ .tag = text };
    }

    fn select(self: Selector, gpa: Allocator, mesh: *const Mesh) Allocator.Error!std.ArrayList(usize) {
        var out: std.ArrayList(usize) = .empty;
        errdefer out.deinit(gpa);
        const id: ?Mesh.TagId = if (self == .tag) mesh.findTag(self.tag) orelse return out else null;
        const bb = if (self == .extremum) mesh.aabb() else fm.Aabb.empty();
        for (mesh.faces.items, 0..) |*face, fi| {
            const matches = switch (self) {
                .all => true,
                .tag => face.hasTag(id.?),
                .sides => @abs(mesh.faceNormal(fi).z) < 0.3,
                .facing => |s| blk: {
                    const n = component(mesh.faceNormal(fi), s.axis);
                    break :blk if (s.positive) n > 0.7 else n < -0.7;
                },
                .extremum => |s| @abs(component(centroid(mesh, mesh.faceCorners(fi)), s.axis) -
                    component(if (s.positive) bb.max else bb.min, s.axis)) < 0.0011,
                .coordinate => |s| blk: {
                    const c = component(centroid(mesh, mesh.faceCorners(fi)), s.axis);
                    break :blk if (s.greater) c > s.value else c < s.value;
                },
            };
            if (matches) try out.append(gpa, fi);
        }
        return out;
    }
};

fn parseAxis(ch: u8) ?Axis {
    return switch (ch) {
        'x' => .x,
        'y' => .y,
        'z' => .z,
        else => null,
    };
}

fn component(v: Vec3, axis: Axis) f64 {
    return switch (axis) {
        .x => v.x,
        .y => v.y,
        .z => v.z,
    };
}

fn centroid(mesh: *const Mesh, corners: []const u32) Vec3 {
    var sum = Vec3.zero;
    for (corners) |i| sum = sum.add(mesh.verts.items[i]);
    return sum.div(@floatFromInt(corners.len));
}

fn outward(gpa: Allocator, mesh: *Mesh) Allocator.Error!void {
    var tri: fm.Triangulator = .empty;
    defer tri.deinit(gpa);
    if (try tri.signedVolume(gpa, mesh) < 0) mesh.flipWinding();
}

fn directedKey(u: u32, v: u32) u64 {
    return (@as(u64, u) << 32) | v;
}

/// Move the selected patch along its average normal (or `direction`) and stitch only its boundary.
/// Returns an owned mesh, leaving the source unchanged.
pub fn extrude(gpa: Allocator, mesh: *const Mesh, selector: Selector, distance: f64, direction: ?Vec3, op_id: u32) Error!Mesh {
    if (!std.math.isFinite(distance)) return error.InvalidValue;
    var selected = try selector.select(gpa, mesh);
    defer selected.deinit(gpa);
    if (selected.items.len == 0) return error.NoSelectedFaces;
    const dir = (direction orelse blk: {
        var total = Vec3.zero;
        for (selected.items) |fi| total = total.add(mesh.faceNormal(fi));
        break :blk total;
    }).normalized();
    if (dir.lenSq() < 1e-12) return error.ZeroExtrusionNormal;
    const offset = dir.scale(distance);

    const missing = std.math.maxInt(u32);
    const lifted = try gpa.alloc(u32, mesh.verts.items.len);
    defer gpa.free(lifted);
    @memset(lifted, missing);
    // Directed pairs cancel only when both sides of an edge belong to the patch.
    var edges: std.AutoHashMapUnmanaged(u64, void) = .empty;
    defer edges.deinit(gpa);
    for (selected.items) |fi| {
        const corners = mesh.faceCorners(fi);
        for (corners, 0..) |u, i| {
            lifted[u] = 0;
            try edges.put(gpa, directedKey(u, corners[(i + 1) % corners.len]), {});
        }
    }

    var out = try mesh.clone(gpa);
    errdefer out.deinit(gpa);
    const cap = try out.internTag(gpa, "cap");
    const wall = try out.internTag(gpa, "wall");
    for (lifted, mesh.verts.items) |*id, p| {
        if (id.* == missing) continue;
        const moved = p.add(offset);
        if (!moved.isFinite()) return error.InvalidValue;
        id.* = try out.addVert(gpa, moved);
    }
    for (selected.items) |fi| {
        const f = &out.faces.items[fi];
        for (out.corners.items[f.start..][0..f.len]) |*v| v.* = lifted[v.*];
        f.op_id = op_id;
        try out.addFaceTag(fi, cap);
    }

    var boundary: std.ArrayList(u64) = .empty;
    defer boundary.deinit(gpa);
    var it = edges.keyIterator();
    while (it.next()) |key| {
        const u: u32 = @intCast(key.* >> 32);
        const v: u32 = @truncate(key.*);
        if (!edges.contains(directedKey(v, u))) try boundary.append(gpa, key.*);
    }
    std.mem.sortUnstable(u64, boundary.items, {}, std.sort.asc(u64));
    for (boundary.items) |key| {
        const u: u32 = @intCast(key >> 32);
        const v: u32 = @truncate(key);
        _ = try out.addFace(gpa, &.{ u, v, lifted[v], lifted[u] }, op_id, wall);
    }
    try outward(gpa, &out);
    return out;
}

fn copyTables(gpa: Allocator, mesh: *const Mesh) Mesh.Error!Mesh {
    var out: Mesh = .{ .next_lineage = mesh.next_lineage };
    errdefer out.deinit(gpa);
    out.tag_bytes = try mesh.tag_bytes.clone(gpa);
    out.tag_spans = try mesh.tag_spans.clone(gpa);
    try out.materials.ensureTotalCapacity(gpa, mesh.materials.items.len);
    for (mesh.materials.items) |src| {
        var mat = src;
        mat.name = try gpa.dupe(u8, src.name);
        out.materials.appendAssumeCapacity(mat);
    }
    return out;
}

fn inherit(dst: *Mesh.Face, src: Mesh.Face, keep_lineage: bool) void {
    dst.tag_ids = src.tag_ids;
    dst.tag_count = src.tag_count;
    dst.mat_id = src.mat_id;
    dst.smooth = src.smooth;
    if (keep_lineage) dst.lineage = src.lineage;
}

/// Move each selected face independently toward its centroid, clamping the inset fraction to
/// the reference range, and optionally move its inner face along the normal by `depth`.
pub fn inset(gpa: Allocator, mesh: *const Mesh, selector: Selector, amount: f64, depth: f64, op_id: u32) Error!Mesh {
    if (!std.math.isFinite(amount) or !std.math.isFinite(depth)) return error.InvalidValue;
    var selected = try selector.select(gpa, mesh);
    defer selected.deinit(gpa);
    if (selected.items.len == 0) return error.NoSelectedFaces;
    var out = try copyTables(gpa, mesh);
    errdefer out.deinit(gpa);
    out.verts = try mesh.verts.clone(gpa);
    const rim = try out.internTag(gpa, "rim");
    const inner = try out.internTag(gpa, "inner");
    var new_corners: std.ArrayList(u32) = .empty;
    defer new_corners.deinit(gpa);
    var remaining: []const usize = selected.items;
    for (mesh.faces.items, 0..) |face, fi| {
        const corners = mesh.faceCorners(fi);
        if (remaining.len == 0 or fi != remaining[0]) {
            const dst = try out.addFace(gpa, corners, face.op_id, null);
            if (mesh.hasUvs()) {
                try out.ensureUvs(gpa);
                const start = out.faces.items[dst].start;
                @memcpy(out.corner_uvs.items[start..][0..face.len], mesh.corner_uvs.items[face.start..][0..face.len]);
            }
            inherit(&out.faces.items[dst], face, true);
            continue;
        }
        remaining = remaining[1..];
        const center = centroid(mesh, corners);
        const offset = if (depth == 0) Vec3.zero else mesh.faceNormal(fi).scale(depth);
        var min_r = std.math.inf(f64);
        for (corners) |v| min_r = @min(min_r, mesh.verts.items[v].sub(center).len());
        const frac = if (min_r > 1e-6) std.math.clamp(amount / min_r, 0.02, 0.92) else 0.2;
        try new_corners.resize(gpa, corners.len);
        for (corners, new_corners.items) |v, *id| {
            const p = mesh.verts.items[v].lerp(center, frac).add(offset);
            if (!p.isFinite()) return error.InvalidValue;
            id.* = try out.addVert(gpa, p);
        }
        for (corners, 0..) |u, i| {
            const j = (i + 1) % corners.len;
            _ = try out.addFace(gpa, &.{ u, corners[j], new_corners.items[j], new_corners.items[i] }, op_id, rim);
        }
        const dst = try out.addFace(gpa, new_corners.items, op_id, null);
        inherit(&out.faces.items[dst], face, true);
        try out.addFaceTag(dst, inner);
    }
    try outward(gpa, &out);
    return out;
}

/// Perform up to four Catmull–Clark steps. A positive crease angle thresholds the
/// dihedral at each step; mesh boundaries stay sharp even without a crease threshold.
pub fn subdiv(gpa: Allocator, mesh: *const Mesh, levels: usize, crease_deg: ?f64, op_id: u32) Error!Mesh {
    if (levels == 0) return mesh.clone(gpa);
    const deg = crease_deg orelse 0;
    const crease_cos: ?f64 = if (deg > 0 and std.math.isFinite(deg)) @cos(fm.math.degToRad(deg)) else null;
    var out = try subdivStep(gpa, mesh, crease_cos, op_id);
    errdefer out.deinit(gpa);
    for (1..@min(levels, 4)) |_| {
        const next = try subdivStep(gpa, &out, crease_cos, op_id);
        out.deinit(gpa);
        out = next;
    }
    return out;
}

const HalfEdge = struct {
    key: u64,
    face: u32,
    corner: u32,

    fn lessThan(_: void, a: HalfEdge, b: HalfEdge) bool {
        return a.key < b.key;
    }
};

const Average = struct {
    sum: Vec3 = .zero,
    count: u32 = 0,

    fn add(self: *Average, p: Vec3) void {
        self.sum = self.sum.add(p);
        self.count += 1;
    }

    fn mean(self: Average) Vec3 {
        return self.sum.div(@floatFromInt(self.count));
    }
};

const VertexPoints = struct {
    faces: Average = .{},
    edges: Average = .{},
    crease: Average = .{},

    fn moved(self: VertexPoints, p: Vec3) Vec3 {
        if (self.crease.count >= 3) return p;
        if (self.crease.count > 0) return self.crease.mean().add(p).scale(0.5);
        if (self.faces.count == 0 or self.edges.count != self.faces.count) return p;
        const n: f64 = @floatFromInt(self.faces.count);
        return self.faces.mean().add(self.edges.mean().scale(2)).add(p.scale(n - 3)).div(n);
    }
};

fn subdivStep(gpa: Allocator, mesh: *const Mesh, crease_cos: ?f64, op_id: u32) Error!Mesh {
    const verts = mesh.verts.items;
    const n_faces = mesh.faces.items.len;
    const points = try gpa.alloc(VertexPoints, verts.len);
    defer gpa.free(points);
    @memset(points, .{});
    const normals = try gpa.alloc(Vec3, if (crease_cos != null) n_faces else 0);
    defer gpa.free(normals);
    for (normals, 0..) |*n, fi| n.* = mesh.faceNormal(fi);
    var edges = try std.ArrayList(HalfEdge).initCapacity(gpa, mesh.corners.items.len);
    defer edges.deinit(gpa);
    const edge_ids = try gpa.alloc(u32, mesh.corners.items.len);
    defer gpa.free(edge_ids);

    var out = try copyTables(gpa, mesh);
    errdefer out.deinit(gpa);
    try out.verts.appendSlice(gpa, verts);
    // Face points follow the original vertices, then edge points in key order.
    for (mesh.faces.items, 0..) |f, fi| {
        const corners = mesh.faceCorners(fi);
        const fp = centroid(mesh, corners);
        _ = try out.addVert(gpa, fp);
        for (corners, 0..) |u, i| {
            points[u].faces.add(fp);
            const v = corners[(i + 1) % corners.len];
            if (u == v) continue;
            edges.appendAssumeCapacity(.{
                .key = edgeKey(u, v),
                .face = @intCast(fi),
                .corner = f.start + @as(u32, @intCast(i)),
            });
        }
    }
    std.mem.sortUnstable(HalfEdge, edges.items, {}, HalfEdge.lessThan);
    var start: usize = 0;
    while (start < edges.items.len) {
        const key = edges.items[start].key;
        var end = start + 1;
        while (end < edges.items.len and edges.items[end].key == key) : (end += 1) {}
        const group = edges.items[start..end];
        const u: u32 = @intCast(key >> 32);
        const v: u32 = @truncate(key);
        const sum = verts[u].add(verts[v]);
        const mid = sum.scale(0.5);
        points[u].edges.add(mid);
        points[v].edges.add(mid);
        const sharp = group.len != 2 or if (crease_cos) |cutoff|
            normals[group[0].face].dot(normals[group[1].face]) < cutoff
        else
            false;
        const ep = if (sharp) blk: {
            points[u].crease.add(mid);
            points[v].crease.add(mid);
            break :blk mid;
        } else sum.add(out.verts.items[verts.len + group[0].face])
            .add(out.verts.items[verts.len + group[1].face]).scale(0.25);
        const id = try out.addVert(gpa, ep);
        for (group) |edge| edge_ids[edge.corner] = id;
        start = end;
    }
    for (out.verts.items[0..verts.len], points) |*p, vals| p.* = vals.moved(p.*);

    for (mesh.faces.items, 0..) |f, fi| {
        const fp: u32 = @intCast(verts.len + fi);
        const corners = mesh.faceCorners(fi);
        const corner_edges = edge_ids[f.start..][0..f.len];
        var first = true;
        for (corners, 0..) |u, i| {
            const prev = if (i == 0) corners.len - 1 else i - 1;
            if (u == corners[(i + 1) % corners.len] or u == corners[prev]) continue;
            const id = try out.addFace(gpa, &.{ u, corner_edges[i], fp, corner_edges[prev] }, op_id, null);
            // One child retains the source lineage; sibling IDs must remain unique in Mesh.
            inherit(&out.faces.items[id], f, first);
            first = false;
        }
    }
    return out;
}

const testing = std.testing;
const test_gpa = testing.allocator;
const primitives = @import("primitives.zig");

test "face extrusion stitches a shared edge only at the patch boundary" {
    var cube = try primitives.box(test_gpa, 2, 2, 2, 1);
    defer cube.deinit(test_gpa);
    const band = try cube.internTag(test_gpa, "Band");
    try cube.addFaceTag(0, band);
    try cube.addFaceTag(5, band);
    _ = try cube.addMaterial(test_gpa, .default);
    var mat = fm.Material.default;
    mat.name = "paint";
    const paint = try cube.addMaterial(test_gpa, mat);
    cube.faces.items[0].mat_id = paint;
    var out = try extrude(test_gpa, &cube, try Selector.parse("  tag:Band "), @sqrt(2.0), null, 7);
    defer out.deinit(test_gpa);
    var inv = try fm.Invariants.compute(test_gpa, &out);
    defer inv.deinit(test_gpa);
    try testing.expect(inv.isValidSolid());
    try testing.expectEqual(@as(usize, 12), inv.faces);
    try testing.expectApproxEqAbs(@as(f64, 16), inv.signed_volume, 1e-12);
    try testing.expectApproxEqAbs(@as(f64, 2), out.aabb().max.x, 1e-12);
    try testing.expectApproxEqAbs(@as(f64, 2), out.aabb().max.z, 1e-12);
    const cap = out.faces.items[0];
    try testing.expect(cap.hasTag(out.findTag("cap").?));
    try testing.expect(cap.hasTag(band));
    try testing.expectEqual(cube.faces.items[0].lineage, cap.lineage);
    try testing.expectEqual(paint, cap.mat_id);
    try testing.expectEqual(@as(u32, 7), cap.op_id);
    try testing.expectError(error.NoSelectedFaces, extrude(test_gpa, &cube, try Selector.parse("tag:band"), 1, null, 2));
    try testing.expectError(error.ZeroExtrusionNormal, extrude(test_gpa, &cube, .all, 1, null, 2));
}

test "face inset preserves the envelope and recesses the selected face" {
    var cube = try primitives.box(test_gpa, 2, 2, 2, 1);
    defer cube.deinit(test_gpa);
    var out = try inset(test_gpa, &cube, try Selector.parse("mAx_Z"), 0.2, -0.25, 9);
    defer out.deinit(test_gpa);
    var inv = try fm.Invariants.compute(test_gpa, &out);
    defer inv.deinit(test_gpa);
    const width = 2 * (1 - 0.2 / @sqrt(2.0));
    const removed = 0.25 * (4 + 2 * width + width * width) / 3.0;
    try testing.expect(inv.isValidSolid());
    try testing.expectApproxEqAbs(@as(f64, 8 - removed), inv.signed_volume, 1e-12);
    try testing.expect(out.aabb().max.eql(cube.aabb().max));
    const inner = out.faces.items[4];
    try testing.expect(inner.hasTag(out.findTag("inner").?));
    try testing.expect(inner.hasTag(out.findTag("top").?));
    try testing.expectEqual(cube.faces.items[0].lineage, inner.lineage);
    try testing.expectEqual(@as(u32, 9), inner.op_id);
    try testing.expectEqual(cube.faces.items[1].op_id, out.faces.items[5].op_id);
}

test "subdivision keeps creased corners through multiple levels and smooths uncreased corners" {
    var cube = try primitives.box(test_gpa, 2, 2, 2, 1);
    defer cube.deinit(test_gpa);
    var sharp = try subdiv(test_gpa, &cube, 2, 55, 3);
    defer sharp.deinit(test_gpa);
    var inv = try fm.Invariants.compute(test_gpa, &sharp);
    defer inv.deinit(test_gpa);
    try testing.expect(inv.isValidSolid());
    try testing.expectEqual(@as(usize, 96), inv.faces);
    try testing.expectApproxEqAbs(@as(f64, 8), inv.signed_volume, 1e-12);
    try testing.expect(sharp.verts.items[0].eql(cube.verts.items[0]));
    var smooth = try subdiv(test_gpa, &cube, 1, 100, 4);
    defer smooth.deinit(test_gpa);
    try testing.expectApproxEqAbs(@as(f64, -5.0 / 9.0), smooth.verts.items[0].x, 1e-12);
    for (smooth.faces.items[0..4]) |*f| {
        try testing.expect(f.hasTag(smooth.findTag("top").?));
        try testing.expectEqual(@as(u32, 4), f.op_id);
    }
}

test "subdivision uses the boundary stencil on an open quad" {
    var quad: Mesh = .empty;
    defer quad.deinit(test_gpa);
    for ([_]Vec3{ .zero, .unit_x, .init(1, 1, 0), .unit_y }) |p| _ = try quad.addVert(test_gpa, p);
    _ = try quad.addFace(test_gpa, &.{ 0, 1, 2, 3 }, 1, null);
    var split = try subdiv(test_gpa, &quad, 1, null, 2);
    defer split.deinit(test_gpa);
    try testing.expect(split.verts.items[0].eql(.init(0.125, 0.125, 0)));
    try testing.expect(split.verts.items[4].eql(.init(0.5, 0.5, 0)));
    try testing.expect(split.verts.items[5].eql(.init(0.5, 0, 0)));
    var inv = try fm.Invariants.compute(test_gpa, &split);
    defer inv.deinit(test_gpa);
    try testing.expectEqual(@as(usize, 8), inv.boundary_edges);
}
