//! Ring and pole construction for solids of revolution.

const std = @import("std");
const mesh = @import("zigui_forma_mesh");
const Mesh = mesh.Mesh;
const Allocator = std.mem.Allocator;
const types = @import("profile_types.zig");
const Point = types.Point;
const Error = types.Error;
const finite = std.math.isFinite;
const clamp = std.math.clamp;
const tau = 2 * std.math.pi;
const float = types.float;

fn near(a: Point, b: Point, eps: f64) bool {
    return std.math.hypot(a[0] - b[0], a[1] - b[1]) < eps;
}

/// Revolve (radius, z) points around Z. Open profiles close to the axis;
/// repeated endpoints make a loop.
pub fn revolve(gpa: Allocator, profile: []const Point, requested: usize, op_id: u32) Error!Mesh {
    if (profile.len < 2) return error.DegenerateProfile;
    const segs = clamp(requested, 6, 128);
    if (profile.len > std.math.maxInt(u32) / (4 * segs) - 2) return error.MeshTooLarge;
    const cleaned = try gpa.alloc(Point, profile.len + 2);
    defer gpa.free(cleaned);
    var count: usize = 1;
    for (profile) |p| {
        if (!finite(p[0]) or !finite(p[1])) return error.NonFinitePoint;
        const next: Point = .{ if (p[0] <= 1e-7) 0 else p[0], p[1] };
        if (count > 1 and near(cleaned[count - 1], next, 1e-9)) continue;
        cleaned[count] = next;
        count += 1;
    }
    if (count < 3) return error.DegenerateProfile;
    const closed = near(cleaned[1], cleaned[count - 1], 1e-7);
    var start: usize = 1;
    if (closed) {
        count -= 1;
        if (count < 4) return error.DegenerateProfile;
    } else {
        if (cleaned[1][0] != 0) {
            start = 0;
            cleaned[0] = .{ 0, cleaned[1][1] };
        }
        if (cleaned[count - 1][0] != 0) {
            cleaned[count] = .{ 0, cleaned[count - 1][1] };
            count += 1;
        }
    }
    const pts = cleaned[start..count];
    const rings = try gpa.alloc(u32, pts.len);
    defer gpa.free(rings);
    var m: Mesh = .empty;
    errdefer m.deinit(gpa);
    const pairs = if (closed) pts.len else pts.len - 1;
    const side = try m.internTag(gpa, "profile");
    const cap = try m.internTag(gpa, "cap");
    for (pts, 0..) |p, i| {
        rings[i] = @intCast(m.verts.items.len);
        if (p[0] == 0) {
            // Segments on the axis have no area; do not emit unreferenced poles.
            if ((i > 0 or closed) and pts[(i + pts.len - 1) % pts.len][0] != 0 or
                (i + 1 < pts.len or closed) and pts[(i + 1) % pts.len][0] != 0)
                _ = try m.addVert(gpa, .init(0, 0, p[1]));
        } else {
            for (0..segs) |j| {
                const a = tau * float(j) / float(segs);
                _ = try m.addVert(gpa, .init(p[0] * @cos(a), p[0] * @sin(a), p[1]));
            }
        }
    }
    var volume_factor: f64 = 0;
    for (0..pairs) |i| {
        const next = (i + 1) % pts.len;
        const r0 = pts[i][0];
        const r1 = pts[next][0];
        if (r0 == 0 and r1 == 0) continue;
        // Each interval contributes the signed volume of a polygonal frustum.
        volume_factor += (pts[next][1] - pts[i][1]) * (r0 * r0 + r0 * r1 + r1 * r1);
        const a = rings[i];
        const b = rings[next];
        for (0..segs) |j| {
            const u: u32 = @intCast(j);
            const v: u32 = @intCast((j + 1) % segs);
            if (r0 == 0) {
                _ = try m.addFace(gpa, &.{ a, b + v, b + u }, op_id, cap);
            } else if (r1 == 0) {
                _ = try m.addFace(gpa, &.{ a + u, a + v, b }, op_id, cap);
            } else {
                _ = try m.addFace(gpa, &.{ a + u, a + v, b + v, b + u }, op_id, side);
            }
        }
    }
    if (!finite(volume_factor) or volume_factor == 0) return error.DegenerateProfile;
    if (volume_factor < 0) m.flipWinding();
    return m;
}
