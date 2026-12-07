//! Nonlinear mesh deformations and half-space trimming.
const std = @import("std");
const geom = @import("zigui_forma_mesh");
const boolean = @import("boolean.zig");
const Allocator = std.mem.Allocator;
const Mesh = geom.Mesh;
const Vec3 = geom.Vec3;
const Triangulator = geom.Triangulator;

pub const Error = boolean.Error;
pub const Axis = @import("placement.zig").Axis;
pub const SimpleMode = enum { bend, twist, taper };
pub const max_curve_points = 256;
pub const remeshVoxel = @import("mesh_voxel.zig").remeshVoxel;

fn bounds(mesh: *const Mesh) Error!geom.Aabb {
    if (mesh.faces.items.len == 0 or mesh.verts.items.len == 0) return error.InvalidGeometry;
    for (mesh.verts.items) |p| if (!p.isFinite()) return error.InvalidGeometry;
    const bb = mesh.aabb();
    if (!bb.size().isFinite()) return error.InvalidGeometry;
    return bb;
}

fn component(p: Vec3, axis: Axis) f64 {
    return p.toArray()[@intFromEnum(axis)];
}

fn basis(axis: Axis) Vec3 {
    return switch (axis) {
        .x => .unit_x,
        .y => .unit_y,
        .z => .unit_z,
    };
}

fn centered(bb: geom.Aabb) Vec3 {
    return bb.min.add(bb.size().scale(0.5));
}

fn fraction(v: f64, span: f64) f64 {
    return if (span > 0) std.math.clamp(v / span, 0, 1) else 0;
}

/// Copy just the face attribute tables; their indices are retained on rebuilt faces.
fn copyAttributes(gpa: Allocator, src: *const Mesh, dst: *Mesh) Error!void {
    dst.next_lineage = src.next_lineage;
    dst.tag_bytes = try src.tag_bytes.clone(gpa);
    dst.tag_spans = try src.tag_spans.clone(gpa);
    for (src.materials.items) |mat| _ = try dst.addMaterial(gpa, mat);
}

fn addFaceLike(gpa: Allocator, mesh: *Mesh, ids: []const u32, uvs: ?[]const ?Mesh.Uv, src: Mesh.Face, op_id: u32) Error!void {
    const fi = try mesh.addFace(gpa, ids, op_id, null);
    const face = &mesh.faces.items[fi];
    face.mat_id = src.mat_id;
    face.tag_ids = src.tag_ids;
    face.tag_count = src.tag_count;
    face.smooth = src.smooth;
    if (uvs) |values| {
        try mesh.ensureUvs(gpa);
        @memcpy(mesh.corner_uvs.items[face.start..][0..face.len], values);
    }
}

fn faceUvs(mesh: *const Mesh, face: Mesh.Face) ?[]const ?Mesh.Uv {
    return if (mesh.hasUvs()) mesh.corner_uvs.items[face.start..][0..face.len] else null;
}

fn triangleUvs(ids: []const u32, uvs: []const ?Mesh.Uv, tri: [3]u32) [3]?Mesh.Uv {
    var out: [3]?Mesh.Uv = undefined;
    for (tri, &out) |id, *uv| uv.* = uvs[std.mem.findScalar(u32, ids, id).?];
    return out;
}

fn mixUv(a: ?Mesh.Uv, b: ?Mesh.Uv, t: f64) ?Mesh.Uv {
    const u = a orelse return null;
    const v = b orelse return null;
    const x: f32 = @floatCast(t);
    return .{ u[0] + (v[0] - u[0]) * x, u[1] + (v[1] - u[1]) * x };
}

fn edgeKey(a: u32, b: u32) u64 {
    return (@as(u64, @min(a, b)) << 32) | @max(a, b);
}

// Triangulate, then subdivide both sides of shared edges in lockstep.
fn subdivide(gpa: Allocator, mesh: *const Mesh, target: f64, op_id: u32) Error!Mesh {
    var out: Mesh = .empty;
    errdefer out.deinit(gpa);
    try copyAttributes(gpa, mesh, &out);
    try out.verts.appendSlice(gpa, mesh.verts.items);
    var tri: Triangulator = .empty;
    defer tri.deinit(gpa);
    for (mesh.faces.items, 0..) |face, fi| {
        const tris = try tri.run(gpa, mesh, fi);
        if (tris.len == 0) return error.InvalidGeometry;
        const source_uvs = faceUvs(mesh, face);
        for (tris) |t| {
            const coords = if (source_uvs) |values| triangleUvs(mesh.faceCorners(fi), values, t) else undefined;
            try addFaceLike(gpa, &out, &t, if (source_uvs != null) &coords else null, face, op_id);
        }
    }

    var faces: std.ArrayList(Mesh.Face) = .empty;
    defer faces.deinit(gpa);
    var corners: std.ArrayList(u32) = .empty;
    defer corners.deinit(gpa);
    var uvs: std.ArrayList(?Mesh.Uv) = .empty;
    defer uvs.deinit(gpa);
    var mids: std.AutoHashMapUnmanaged(u64, u32) = .empty;
    defer mids.deinit(gpa);
    for (0..4) |_| {
        // ponytail: four uniform passes keep neighboring faces conforming; use adaptive shared-edge splits for denser warps.
        if (out.faces.items.len > 10_000 or !hasLongEdge(&out, target * 1.15)) break;
        std.mem.swap(std.ArrayList(Mesh.Face), &out.faces, &faces);
        std.mem.swap(std.ArrayList(u32), &out.corners, &corners);
        std.mem.swap(std.ArrayList(?Mesh.Uv), &out.corner_uvs, &uvs);
        out.faces.clearRetainingCapacity();
        out.corners.clearRetainingCapacity();
        out.corner_uvs.clearRetainingCapacity();
        mids.clearRetainingCapacity();
        try out.reserve(gpa, 0, faces.items.len * 4, faces.items.len * 12);
        for (faces.items) |face| {
            const a, const b, const c = corners.items[face.start..][0..3].*;
            const ab = try midpoint(gpa, &out, &mids, a, b);
            const bc = try midpoint(gpa, &out, &mids, b, c);
            const ca = try midpoint(gpa, &out, &mids, c, a);
            const ids = [_][3]u32{ .{ a, ab, ca }, .{ ab, b, bc }, .{ ca, bc, c }, .{ ab, bc, ca } };
            var mapped: [4][3]?Mesh.Uv = undefined;
            if (uvs.items.len != 0) {
                const ua, const ub, const uc = uvs.items[face.start..][0..3].*;
                const uab = mixUv(ua, ub, 0.5);
                const ubc = mixUv(ub, uc, 0.5);
                const uca = mixUv(uc, ua, 0.5);
                mapped = .{ .{ ua, uab, uca }, .{ uab, ub, ubc }, .{ uca, ubc, uc }, .{ uab, ubc, uca } };
            }
            for (ids, 0..) |t, i|
                try addFaceLike(gpa, &out, &t, if (uvs.items.len > 0) &mapped[i] else null, face, op_id);
        }
    }
    return out;
}

fn hasLongEdge(mesh: *const Mesh, target: f64) bool {
    const p = mesh.verts.items;
    for (0..mesh.faces.items.len) |fi| {
        const a, const b, const c = mesh.faceCorners(fi)[0..3].*;
        for ([_][2]u32{ .{ a, b }, .{ b, c }, .{ c, a } }) |e|
            if (p[e[0]].sub(p[e[1]]).lenSq() > target * target) return true;
    }
    return false;
}

fn midpoint(gpa: Allocator, mesh: *Mesh, mids: *std.AutoHashMapUnmanaged(u64, u32), a: u32, b: u32) Error!u32 {
    const entry = try mids.getOrPut(gpa, edgeKey(a, b));
    if (!entry.found_existing)
        entry.value_ptr.* = try mesh.addVert(gpa, mesh.verts.items[a].lerp(mesh.verts.items[b], 0.5));
    return entry.value_ptr.*;
}

fn finishDeform(out: *Mesh) Error!void {
    const bb = try bounds(out);
    const origin = centered(bb);
    const p = out.verts.items;
    var vol6: f64 = 0;
    for (0..out.faces.items.len) |fi| {
        const a, const b, const c = out.faceCorners(fi)[0..3].*;
        const ab = p[b].sub(p[a]);
        const ac = p[c].sub(p[a]);
        const area = ab.cross(ac);
        const scale_sq = @max(ab.lenSq(), ac.lenSq());
        if (area.len() <= scale_sq * 1e-12) return error.InvalidGeometry;
        vol6 += p[a].sub(origin).dot(area);
    }
    if (!std.math.isFinite(vol6)) return error.InvalidGeometry;
    if (vol6 < 0) out.flipWinding();
}

/// Bounds-relative bend, twist or taper. Zero subdivisions selects an automatic density.
pub fn deformSimple(gpa: Allocator, mesh: *const Mesh, mode: SimpleMode, axis: Axis, angle_deg: f64, factor: f64, subdivs: usize, op_id: u32) Error!Mesh {
    if (!std.math.isFinite(angle_deg) or !std.math.isFinite(factor)) return error.InvalidGeometry;
    const bb = try bounds(mesh);
    const center = centered(bb);
    const span = component(bb.size(), axis);
    const steps: f64 = if (subdivs != 0) @floatFromInt(std.math.clamp(subdivs, 2, 24)) else switch (mode) {
        .taper => 8,
        .bend, .twist => std.math.clamp(@ceil(@abs(angle_deg) / 12), 8, 24),
    };
    var out = try subdivide(gpa, mesh, @max(span / steps, 1e-4), op_id);
    errdefer out.deinit(gpa);
    const along = basis(axis);
    const inward: Vec3 = if (axis == .z) .unit_x else .unit_z;
    const angle = geom.math.degToRad(angle_deg);
    const taper = std.math.clamp(factor, -0.95, 4);
    for (out.verts.items) |*p| {
        const rel = p.sub(center);
        const t = rel.dot(along);
        const u = fraction(component(p.sub(bb.min), axis), span);
        p.* = switch (mode) {
            .twist => center.add(switch (axis) {
                .x => rel.rotateX((u - 0.5) * angle),
                .y => rel.rotateY((u - 0.5) * angle),
                .z => rel.rotateZ((u - 0.5) * angle),
            }),
            .taper => p.add(rel.sub(along.scale(t)).scale(u * taper)),
            .bend => blk: {
                if (span == 0 or @abs(angle) <= 1e-5) break :blk p.*;
                const r = span / angle;
                const theta = t / r;
                const h = rel.dot(inward);
                const s = @sin(theta / 2);
                break :blk p.add(along.scale((r - h) * @sin(theta) - t)).add(inward.scale(2 * (r - h) * s * s));
            },
        };
    }
    try finishDeform(&out);
    return out;
}

const Frame = struct {
    p: Vec3,
    s: f64,
    n: Vec3 = .zero,
    b: Vec3 = .zero,
};

/// Map the source axis to arc length and carry the cross section in a parallel-transport frame.
pub fn deformCurve(gpa: Allocator, mesh: *const Mesh, path: []const Vec3, axis: Axis, op_id: u32) Error!Mesh {
    const bb = try bounds(mesh);
    if (path.len < 2 or path.len > max_curve_points) return error.InvalidGeometry;
    var buf: [max_curve_points]Frame = undefined;
    var count: usize = 0;
    for (path) |p| {
        if (!p.isFinite()) return error.InvalidGeometry;
        const prev = if (count > 0) buf[count - 1] else Frame{ .p = p, .s = 0 };
        const length = p.sub(prev.p).len();
        if (count > 0 and length <= 1e-15) continue;
        const s = prev.s + length;
        if (!std.math.isFinite(s)) return error.InvalidGeometry;
        if (count > 0 and s <= prev.s) continue;
        buf[count] = .{ .p = p, .s = s };
        count += 1;
    }
    if (count < 2) return error.InvalidGeometry;
    const frames = buf[0..count];
    var prev_t = frames[1].p.sub(frames[0].p).normalized();
    var n = prev_t.cross(if (@abs(prev_t.z) < 0.9) Vec3.unit_z else Vec3.unit_y).normalized();
    frames[0].n = n;
    frames[0].b = prev_t.cross(n);
    for (1..count) |i| {
        const t = frames[@min(i + 1, count - 1)].p.sub(frames[i - 1].p).normalized();
        const cross = prev_t.cross(t);
        const cosine = prev_t.dot(t);
        if (t.lenSq() == 0 or cosine <= -1 + 1e-12) return error.InvalidGeometry;
        // Shortest rotation from prev_t to t (Rodrigues, with cross carrying sin(theta)).
        n = n.add(cross.cross(n)).add(cross.cross(cross.cross(n)).div(1 + cosine)).normalized();
        frames[i].n = n;
        frames[i].b = t.cross(n).normalized();
        prev_t = t;
    }
    const span = component(bb.size(), axis);
    const steps: f64 = @floatFromInt(std.math.clamp(count, 8, 24));
    var out = try subdivide(gpa, mesh, @max(span / steps, 1e-4), op_id);
    errdefer out.deinit(gpa);
    const center = centered(bb);
    const length = frames[count - 1].s;
    for (out.verts.items) |*p| {
        const s = fraction(component(p.sub(bb.min), axis), span) * length;
        var lo: usize = 0;
        var hi = count - 1;
        while (hi - lo > 1) {
            const mid = (lo + hi) / 2;
            if (frames[mid].s < s) lo = mid else hi = mid;
        }
        const a, const b = .{ frames[lo], frames[hi] };
        const u = fraction(s - a.s, b.s - a.s);
        const rel = p.sub(center);
        const x = if (axis == .x) rel.y else rel.x;
        const y = if (axis == .z) rel.y else rel.z;
        p.* = a.p.lerp(b.p, u).add(a.n.lerp(b.n, u).normalized().scale(x)).add(a.b.lerp(b.b, u).normalized().scale(y));
    }
    try finishDeform(&out);
    return out;
}

/// Trilinear bounds-to-cage map. Corner order is [000, 100, 010, 110, 001, 101, 011, 111].
pub fn deformLattice(gpa: Allocator, mesh: *const Mesh, cage: [8]Vec3, op_id: u32) Error!Mesh {
    const bb = try bounds(mesh);
    for (cage) |p| if (!p.isFinite()) return error.InvalidGeometry;
    const span = bb.size();
    var out = try subdivide(gpa, mesh, @max(span.z / 6, 1e-4), op_id);
    errdefer out.deinit(gpa);
    for (out.verts.items) |*p| {
        const d = p.sub(bb.min);
        const x = fraction(d.x, span.x);
        const y = fraction(d.y, span.y);
        const z = fraction(d.z, span.z);
        const bottom = cage[0].lerp(cage[1], x).lerp(cage[2].lerp(cage[3], x), y);
        const top = cage[4].lerp(cage[5], x).lerp(cage[6].lerp(cage[7], x), y);
        p.* = bottom.lerp(top, z);
    }
    try finishDeform(&out);
    return out;
}

/// Trim at `normalize(normal) ∙ p = offset`, keeping the negative half-space unless clear_inner is set.
/// Capping uses the solid Boolean kernel so disconnected cut contours and holes are handled together.
pub fn bisect(gpa: Allocator, mesh: *const Mesh, normal: Vec3, offset: f64, clear_inner: bool, cap: bool, op_id: u32) Error!Mesh {
    const scale = @max(@abs(normal.x), @abs(normal.y), @abs(normal.z));
    if (!normal.isFinite() or scale == 0 or !std.math.isFinite(offset)) return error.InvalidGeometry;
    if (mesh.faces.items.len == 0) return .empty;
    const bb = try bounds(mesh);
    const center = centered(bb);
    const n = normal.div(scale).normalized().scale(if (clear_inner) -1 else 1);
    const local_offset = (if (clear_inner) -offset else offset) - center.dot(n);
    if (!std.math.isFinite(local_offset)) return error.InvalidGeometry;
    const diagonal = bb.size().len();
    if (!(diagonal > 0 and std.math.isFinite(diagonal))) return error.InvalidGeometry;
    const eps = diagonal * 1e-10;
    var min: f64 = std.math.inf(f64);
    var max = -min;
    for (mesh.verts.items) |p| {
        const d = p.sub(center).dot(n) - local_offset;
        min = @min(min, d);
        max = @max(max, d);
    }
    if (max <= eps) return mesh.clone(gpa);
    if (min >= -eps) return .empty;
    if (!cap) return clipOpen(gpa, mesh, center, n, local_offset, eps, op_id);

    const plane_center = n.scale(local_offset);
    const extent = diagonal * 2;
    if (!std.math.isFinite(extent)) return error.InvalidGeometry;
    const u = (if (@abs(n.z) < 0.9) Vec3.unit_z else Vec3.unit_x).cross(n).normalized().scale(extent);
    const v = n.cross(u);
    var cutter: Mesh = .empty;
    defer cutter.deinit(gpa);
    const rim = [_]Vec3{ u.neg().sub(v), u.sub(v), u.add(v), v.sub(u) };
    for ([_]f64{ 0, extent }) |height| {
        const c = plane_center.add(n.scale(height));
        for (rim) |r| _ = try cutter.addVert(gpa, c.add(r));
    }
    const cap_tag = try cutter.internTag(gpa, "bisect_cap");
    _ = try cutter.addFace(gpa, &.{ 3, 2, 1, 0 }, op_id, cap_tag);
    _ = try cutter.addFace(gpa, &.{ 4, 5, 6, 7 }, op_id, null);
    for (0..4) |i| {
        const a: u32 = @intCast(i);
        const b = (a + 1) % 4;
        _ = try cutter.addFace(gpa, &.{ a, b, b + 4, a + 4 }, op_id, null);
    }
    var local = try bisectOperand(gpa, mesh, diagonal * 1e-9, op_id);
    defer local.deinit(gpa);
    local.translate(center.neg());
    var out = try boolean.apply(gpa, &local, &cutter, .cut, op_id);
    out.translate(center);
    return out;
}

// The Boolean kernel partitions convex planar faces. Keep them whole, but split concave
// n-gons and warped faces (for example, the quads from voxel remeshing) before cutting.
fn bisectOperand(gpa: Allocator, mesh: *const Mesh, eps: f64, op_id: u32) Error!Mesh {
    var out: Mesh = .empty;
    errdefer out.deinit(gpa);
    try copyAttributes(gpa, mesh, &out);
    try out.verts.appendSlice(gpa, mesh.verts.items);
    var tri: Triangulator = .empty;
    defer tri.deinit(gpa);
    const verts = mesh.verts.items;
    for (mesh.faces.items, 0..) |face, fi| {
        const ids = mesh.faceCorners(fi);
        var split = false;
        if (ids.len > 3) {
            const n = mesh.faceNormal(fi);
            const p = verts[ids[0]];
            for (ids, 0..) |id, i| {
                const a = verts[id];
                const b = verts[ids[(i + 1) % ids.len]];
                const c = verts[ids[(i + 2) % ids.len]];
                if (@abs(a.sub(p).dot(n)) > eps or b.sub(a).cross(c.sub(b)).dot(n) < -eps * eps) {
                    split = true;
                    break;
                }
            }
        }
        if (split) {
            for (try tri.run(gpa, mesh, fi)) |t| try addFaceLike(gpa, &out, &t, null, face, op_id);
        } else {
            try addFaceLike(gpa, &out, ids, null, face, op_id);
        }
    }
    return out;
}

fn clipOpen(gpa: Allocator, mesh: *const Mesh, center: Vec3, n: Vec3, offset: f64, eps: f64, op_id: u32) Error!Mesh {
    var out: Mesh = .empty;
    errdefer out.deinit(gpa);
    try copyAttributes(gpa, mesh, &out);
    const input = mesh.verts.items;
    const distances = try gpa.alloc(f64, input.len);
    defer gpa.free(distances);
    for (input, distances) |p, *d| {
        const raw = p.sub(center).dot(n) - offset;
        d.* = if (@abs(raw) <= eps) 0 else raw;
    }
    const kept = try gpa.alloc(u32, input.len);
    defer gpa.free(kept);
    @memset(kept, std.math.maxInt(u32));
    var cuts: std.AutoHashMapUnmanaged(u64, u32) = .empty;
    defer cuts.deinit(gpa);
    var ring: std.ArrayList(u32) = .empty;
    defer ring.deinit(gpa);
    var triangulator: Triangulator = .empty;
    defer triangulator.deinit(gpa);
    for (mesh.faces.items, 0..) |face, fi| {
        const ids = mesh.faceCorners(fi);
        const uvs = faceUvs(mesh, face);
        var has_in = false;
        var has_out = false;
        for (ids) |id| {
            has_in = has_in or distances[id] < 0;
            has_out = has_out or distances[id] > 0;
        }
        if (!has_out) {
            ring.clearRetainingCapacity();
            for (ids) |id| try ring.append(gpa, try keepVert(gpa, &out, kept, input, id));
            try addFaceLike(gpa, &out, ring.items, uvs, face, op_id);
        } else if (has_in) {
            // A concave n-gon can split into several pieces; clip its triangles instead of connecting the pieces.
            for (try triangulator.run(gpa, mesh, fi)) |ids3| {
                var poly: [4]u32 = undefined;
                var coords: [4]?Mesh.Uv = undefined;
                const uvs3 = if (uvs) |values| triangleUvs(ids, values, ids3) else undefined;
                var len: usize = 0;
                for (ids3, 0..) |a, i| {
                    const b = ids3[(i + 1) % 3];
                    const da, const db = .{ distances[a], distances[b] };
                    if (da <= 0) {
                        poly[len] = try keepVert(gpa, &out, kept, input, a);
                        if (uvs != null) coords[len] = uvs3[i];
                        len += 1;
                    }
                    if ((da < 0 and db > 0) or (da > 0 and db < 0)) {
                        const entry = try cuts.getOrPut(gpa, edgeKey(a, b));
                        const t = da / (da - db);
                        if (!entry.found_existing)
                            entry.value_ptr.* = try out.addVert(gpa, input[a].lerp(input[b], t));
                        poly[len] = entry.value_ptr.*;
                        if (uvs != null) coords[len] = mixUv(uvs3[i], uvs3[(i + 1) % 3], t);
                        len += 1;
                    }
                }
                if (len >= 3) try addFaceLike(gpa, &out, poly[0..len], if (uvs != null) coords[0..len] else null, face, op_id);
            }
        }
    }
    return out;
}

fn keepVert(gpa: Allocator, out: *Mesh, kept: []u32, input: []const Vec3, id: u32) Error!u32 {
    if (kept[id] == std.math.maxInt(u32)) kept[id] = try out.addVert(gpa, input[id]);
    return kept[id];
}

const testing = std.testing;
const primitives = @import("primitives.zig");

fn expectSolid(mesh: *const Mesh) !f64 {
    var inv = try geom.Invariants.compute(testing.allocator, mesh);
    defer inv.deinit(testing.allocator);
    try testing.expect(inv.watertight and inv.consistent_winding and inv.degenerate_faces == 0);
    return inv.signed_volume;
}

test "simple deformations curve, rotate and taper without creating seams" {
    const gpa = testing.allocator;
    var source = try primitives.box(gpa, 2, 1, 4, 1);
    defer source.deinit(gpa);
    var mat = geom.Material.default;
    mat.name = "rim";
    mat.color = .{ 1, 0, 0, 1 };
    try source.assignMaterial(gpa, mat, "top");
    try source.ensureUvs(gpa);
    source.corner_uvs.items[0..4].* = .{ .{ 0, 0 }, .{ 1, 0 }, .{ 1, 1 }, .{ 0, 1 } };
    var taper = try deformSimple(gpa, &source, .taper, .z, 45, -0.5, 0, 2);
    defer taper.deinit(gpa);
    try testing.expectApproxEqAbs(@as(f64, 0.5), taper.verts.items[5].x, 1e-12);
    try testing.expectApproxEqAbs(@as(f64, 14.0 / 3.0), try expectSolid(&taper), 1e-10);
    for (taper.faces.items, 0..) |f, fi| {
        if (f.hasTag(taper.findTag("top").?)) {
            try testing.expectEqualStrings("rim", taper.materials.items[f.mat_id].name);
            for (taper.faceCorners(fi), faceUvs(&taper, f).?) |id, uv| {
                const p = taper.verts.items[id];
                try testing.expectApproxEqAbs(p.x + 0.5, @as(f64, uv.?[0]), 1e-7);
                try testing.expectApproxEqAbs(p.y * 2 + 0.5, @as(f64, uv.?[1]), 1e-7);
            }
        }
        try testing.expectEqual(@as(u32, 2), f.op_id);
    }
    var twist = try deformSimple(gpa, &source, .twist, .z, 90, 0, 0, 2);
    defer twist.deinit(gpa);
    try testing.expectApproxEqAbs(@as(f64, 0.5 / @sqrt(2.0)), twist.verts.items[5].y, 1e-12);
    try testing.expectApproxEqAbs(@as(f64, 8), try expectSolid(&twist), 0.2);
    var bend = try deformSimple(gpa, &source, .bend, .z, 90, 0, 0, 2);
    defer bend.deinit(gpa);
    try testing.expect(bend.aabb().max.x > 1.3);
    try testing.expect(try expectSolid(&bend) > 0);
}

test "curve follows arc length; lattice uses bit-ordered corners" {
    const gpa = testing.allocator;
    var rod = try primitives.box(gpa, 4, 0.2, 0.3, 1);
    defer rod.deinit(gpa);
    var curve = try deformCurve(gpa, &rod, &.{ .zero, .init(1, 0, 0), .init(1, 0, 0), .init(1, 3, 0) }, .x, 2);
    defer curve.deinit(gpa);
    try testing.expectApproxEqAbs(@as(f64, 3), curve.aabb().max.y, 1e-12);
    // The middle of the rod is halfway down the path, not at the middle control point (1,0,0).
    var found_middle = false;
    for (curve.verts.items) |p| if (@abs(p.x - 1) < 1e-12 and @abs(p.y - 1) < 1e-12) {
        found_middle = true;
        break;
    };
    try testing.expect(found_middle);
    try testing.expect(try expectSolid(&curve) > 0);
    try testing.expectError(error.InvalidGeometry, deformCurve(gpa, &rod, &.{ .zero, .zero }, .x, 2));

    var lattice = try deformLattice(gpa, &rod, .{
        .init(-1, -1, -1), .init(1, -1, -1), .init(-1, 1, -1), .init(1, 1, -1),
        .init(0, 0, 1),    .init(1, 0, 1),   .init(0, 1, 1),   .init(1, 1, 1),
    }, 3);
    defer lattice.deinit(gpa);
    try testing.expect(Vec3.init(0, 1, 1).eql(lattice.verts.items[7]));
    try testing.expectApproxEqAbs(@as(f64, 14.0 / 3.0), try expectSolid(&lattice), 1e-10);
}

test "lattice fails when the cage collapses the mesh to a point" {
    const gpa = testing.allocator;
    var box = try primitives.box(gpa, 2, 2, 2, 1);
    defer box.deinit(gpa);
    try testing.expectError(error.InvalidGeometry, deformLattice(gpa, &box, @splat(.zero), 2));
}

test "bisect keeps either half, caps outward or leaves an open planar rim" {
    const gpa = testing.allocator;
    var source = try primitives.box(gpa, 2, 2, 2, 1);
    defer source.deinit(gpa);
    source.translate(.init(30, -12, 0));
    for ([_]bool{ false, true }) |clear_inner| {
        var solid = try bisect(gpa, &source, .init(0, 0, 2), 0.25, clear_inner, true, 2);
        defer solid.deinit(gpa);
        try testing.expectApproxEqAbs(@as(f64, if (clear_inner) 3 else 5), try expectSolid(&solid), 1e-10);
        const tag = solid.findTag("bisect_cap").?;
        for (solid.faces.items, 0..) |face, fi| {
            if (!face.hasTag(tag)) continue;
            try testing.expectApproxEqAbs(@as(f64, if (clear_inner) -1 else 1), solid.faceNormal(fi).z, 1e-12);
            for (solid.faceCorners(fi)) |id| try testing.expectApproxEqAbs(@as(f64, 0.25), solid.verts.items[id].z, 1e-12);
        }
    }
    var open = try bisect(gpa, &source, .unit_z, 0.25, false, false, 2);
    defer open.deinit(gpa);
    var inv = try geom.Invariants.compute(gpa, &open);
    defer inv.deinit(gpa);
    try testing.expect(inv.boundary_edges > 0 and inv.non_manifold_edges == 0);
    try testing.expect(open.findTag("bisect_cap") == null);
    try testing.expectApproxEqAbs(@as(f64, 0.25), open.aabb().max.z, 1e-12);
}

test "capped bisect preserves the bore of an annular solid" {
    const gpa = testing.allocator;
    var ring = try primitives.pipe(gpa, 2, 1, 2, 16, 1);
    defer ring.deinit(gpa);
    var half = try bisect(gpa, &ring, .init(0.2, -0.1, 1), 0, false, true, 2);
    defer half.deinit(gpa);
    var inv = try geom.Invariants.compute(gpa, &half);
    defer inv.deinit(gpa);
    try testing.expect(inv.isValidSolid());
    try testing.expectEqual(@as(i64, 1), inv.genus);
    try testing.expectApproxEqAbs(24 * @sin(std.math.pi / 8.0), inv.signed_volume, 1e-8);
    const n = Vec3.init(0.2, -0.1, 1).normalized();
    const cap = half.findTag("bisect_cap").?;
    for (half.faces.items, 0..) |face, fi| {
        if (!face.hasTag(cap)) continue;
        try testing.expectApproxEqAbs(@as(f64, 1), half.faceNormal(fi).dot(n), 1e-8);
        for (half.faceCorners(fi)) |id| try testing.expect(@abs(half.verts.items[id].dot(n)) < 1e-8);
    }
}
