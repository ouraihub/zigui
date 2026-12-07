//! Capped right-handed thread shaft along +Z, with tapered runout at both ends.
const std = @import("std");
const mesh = @import("zigui_forma_mesh");
const ring_solid = @import("ring_solid.zig");
const Mesh = mesh.Mesh;
const Allocator = std.mem.Allocator;

pub const Error = Mesh.Error || error{InvalidDimension};

/// The shaft spans [0, pitch * turns]. The caller owns the returned mesh.
pub fn make(gpa: Allocator, r_min: f64, r_maj: f64, pitch: f64, turns: f64, segs_in: usize, op_id: u32) Error!Mesh {
    const height = pitch * turns;
    if (!std.math.isFinite(r_min) or !std.math.isFinite(r_maj) or !std.math.isFinite(height) or
        r_min <= 1e-5 or r_maj <= r_min + 1e-5 or pitch <= 1e-5 or turns <= 0.25)
        return error.InvalidDimension;

    const segs = std.math.clamp(segs_in, 12, 96);
    const steps: usize = @intFromFloat(std.math.clamp(@ceil(turns * 8), 8, 128));
    const n: f64 = @floatFromInt(segs);
    const depth = r_maj - r_min;
    const runout = 0.35 * pitch;
    var m: Mesh = .empty;
    errdefer m.deinit(gpa);
    try ring_solid.reserve(gpa, &m, steps + 1, segs);
    for (0..steps + 1) |i| {
        const u = @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(steps));
        const z = u * height;
        const fade = @min(1, @min(z, height - z) / runout);
        for (0..segs) |j| {
            const frac = @as(f64, @floatFromInt(j)) / n;
            const a = 2 * std.math.pi * frac;
            const phase = @mod(z / pitch - frac, 1);
            // Root flat, rising flank, crest flat, falling flank.
            const wave = std.math.clamp(@min((phase - 0.12) / 0.32, 1 - (phase - 0.56) / 0.32), 0, 1);
            const r = r_min + depth * wave * fade;
            _ = try m.addVert(gpa, .init(r * @cos(a), r * @sin(a), z));
        }
    }
    try ring_solid.close(gpa, &m, segs, op_id, "thread");
    return m;
}

test "fractional thread has circular runout caps and a helical crest" {
    const t = std.testing;
    const gpa = t.allocator;
    const segs = 32;
    var m = try make(gpa, 2, 2.5, 0.8, 1.375, segs, 7);
    defer m.deinit(gpa);
    var inv = try mesh.Invariants.compute(gpa, &m);
    defer inv.deinit(gpa);
    try t.expect(inv.isValidSolid());
    try t.expect(inv.signed_volume > 0);
    try t.expectEqual(@as(usize, 0), inv.degenerate_faces);
    try t.expectApproxEqAbs(@as(f64, 1.1), inv.bbox_max[2], 1e-12);
    const verts = m.verts.items;
    for (0..segs) |i| {
        for ([_]mesh.Vec3{ verts[i], verts[verts.len - segs + i] }) |v| {
            try t.expectApproxEqAbs(@as(f64, 2), @sqrt(v.x * v.x + v.y * v.y), 1e-12);
        }
    }
    // Half a pitch along +Z rotates the crest by half a revolution.
    try t.expectApproxEqAbs(@as(f64, 2.5), verts[4 * segs].x, 1e-12);
    try t.expectApproxEqAbs(@as(f64, -2.5), verts[8 * segs + segs / 2].x, 1e-12);
    try t.expectApproxEqAbs(@as(f64, 2), verts[8 * segs].x, 1e-12);
}

test "thread rejects nonfinite and undersized dimensions" {
    const t = std.testing;
    try t.expectError(error.InvalidDimension, make(t.allocator, 2, 2, 1, 2, 24, 0));
    try t.expectError(error.InvalidDimension, make(t.allocator, 2, 3, 1, 0.25, 24, 0));
    try t.expectError(error.InvalidDimension, make(t.allocator, 2, 3, std.math.nan(f64), 2, 24, 0));
}
