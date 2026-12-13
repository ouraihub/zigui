//! Half-space trimming with either an open rim or a solid Boolean cap.

const std = @import("std");
const geom = @import("zigui_forma_mesh");
const boolean = @import("boolean.zig");
const Allocator = std.mem.Allocator;
const Mesh = geom.Mesh;
const Vec3 = geom.Vec3;
const Triangulator = geom.Triangulator;
const Error = boolean.Error;
const rebuild = @import("mesh_rebuild.zig");

/// Trim at `normalize(normal) ∙ p = offset`. Keep the negative half-space unless clear_inner
/// is set. The solid Boolean kernel caps disconnected cut contours and holes together.
pub fn bisect(
    gpa: Allocator,
    mesh: *const Mesh,
    normal: Vec3,
    offset: f64,
    clear_inner: bool,
    cap: bool,
    op_id: u32,
) Error!Mesh {
    const scale = @max(@abs(normal.x), @abs(normal.y), @abs(normal.z));
    if (!normal.isFinite() or scale == 0 or !std.math.isFinite(offset))
        return error.InvalidGeometry;
    if (mesh.faces.items.len == 0) return .empty;
    const bb = try rebuild.bounds(mesh);
    const center = rebuild.centered(bb);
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
    const up = if (@abs(n.z) < 0.9) Vec3.unit_z else Vec3.unit_x;
    const u = up.cross(n).normalized().scale(extent);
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
    try rebuild.copyAttributes(gpa, mesh, &out);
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
            for (try tri.run(gpa, mesh, fi)) |t|
                try rebuild.addFaceLike(gpa, &out, &t, null, face, op_id);
        } else {
            try rebuild.addFaceLike(gpa, &out, ids, null, face, op_id);
        }
    }
    return out;
}

fn clipOpen(
    gpa: Allocator,
    mesh: *const Mesh,
    center: Vec3,
    n: Vec3,
    offset: f64,
    eps: f64,
    op_id: u32,
) Error!Mesh {
    var out: Mesh = .empty;
    errdefer out.deinit(gpa);
    try rebuild.copyAttributes(gpa, mesh, &out);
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
        const uvs = rebuild.faceUvs(mesh, face);
        var has_in = false;
        var has_out = false;
        for (ids) |id| {
            has_in = has_in or distances[id] < 0;
            has_out = has_out or distances[id] > 0;
        }
        if (!has_out) {
            ring.clearRetainingCapacity();
            for (ids) |id| try ring.append(gpa, try keepVert(gpa, &out, kept, input, id));
            try rebuild.addFaceLike(gpa, &out, ring.items, uvs, face, op_id);
        } else if (has_in) {
            // A concave n-gon can split into several pieces. Clip its triangles
            // instead of connecting the pieces.
            for (try triangulator.run(gpa, mesh, fi)) |ids3| {
                var poly: [4]u32 = undefined;
                var coords: [4]?Mesh.Uv = undefined;
                const uvs3 = if (uvs) |values|
                    rebuild.triangleUvs(ids, values, ids3)
                else
                    undefined;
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
                        const entry = try cuts.getOrPut(gpa, rebuild.edgeKey(a, b));
                        const t = da / (da - db);
                        if (!entry.found_existing)
                            entry.value_ptr.* = try out.addVert(gpa, input[a].lerp(input[b], t));
                        poly[len] = entry.value_ptr.*;
                        if (uvs != null) coords[len] = rebuild.mixUv(uvs3[i], uvs3[(i + 1) % 3], t);
                        len += 1;
                    }
                }
                if (len >= 3) {
                    const mapped = if (uvs != null) coords[0..len] else null;
                    try rebuild.addFaceLike(gpa, &out, poly[0..len], mapped, face, op_id);
                }
            }
        }
    }
    return out;
}

fn keepVert(gpa: Allocator, out: *Mesh, kept: []u32, input: []const Vec3, id: u32) Error!u32 {
    if (kept[id] == std.math.maxInt(u32)) kept[id] = try out.addVert(gpa, input[id]);
    return kept[id];
}
