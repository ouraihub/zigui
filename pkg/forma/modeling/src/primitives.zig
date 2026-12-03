//! 水密、外法线朝外、带语义标签的基本体。Z 轴向上，中心在原点。
//! 返回的网格归调用方所有，用 `deinit` 释放。

const std = @import("std");
const forma_mesh = @import("zigui_forma_mesh");

const Allocator = std.mem.Allocator;
const Mesh = forma_mesh.Mesh;
const Vec3 = forma_mesh.Vec3;
const pi = std.math.pi;

pub const Error = error{
    /// 尺寸不是有限正数，或几个尺寸之间的关系不成立（如管子内径不小于外径）。
    InvalidDimension,
} || Mesh.Error;

fn positive(x: f64) bool {
    return std.math.isFinite(x) and x > 1e-9;
}

/// 轴对齐长方体，尺寸 (sx, sy, sz)。面标签：top、bottom、front、back、left、right。
pub fn box(gpa: Allocator, sx: f64, sy: f64, sz: f64, op_id: u32) Error!Mesh {
    if (!positive(sx) or !positive(sy) or !positive(sz)) return error.InvalidDimension;
    const hx = sx * 0.5;
    const hy = sy * 0.5;
    const hz = sz * 0.5;
    var m: Mesh = .empty;
    errdefer m.deinit(gpa);
    try m.reserve(gpa, 8, 6, 24);
    for ([_]Vec3{
        .init(-hx, -hy, -hz), .init(hx, -hy, -hz), .init(hx, hy, -hz), .init(-hx, hy, -hz),
        .init(-hx, -hy, hz),  .init(hx, -hy, hz),  .init(hx, hy, hz),  .init(-hx, hy, hz),
    }) |p| _ = try m.addVert(gpa, p);
    const faces = [_]struct { [4]u32, []const u8 }{
        .{ .{ 4, 5, 6, 7 }, "top" },   .{ .{ 0, 3, 2, 1 }, "bottom" },
        .{ .{ 0, 1, 5, 4 }, "front" }, .{ .{ 2, 3, 7, 6 }, "back" },
        .{ .{ 3, 0, 4, 7 }, "left" },  .{ .{ 1, 2, 6, 5 }, "right" },
    };
    for (faces) |f| _ = try m.addFace(gpa, &f[0], op_id, try m.internTag(gpa, f[1]));
    return m;
}

/// 正 N 棱柱（段数大时近似圆柱），轴沿 Z，z ∈ [-h/2, h/2]。第 0 个顶点在 +X。
pub fn cylinder(gpa: Allocator, radius: f64, height: f64, segs: usize, op_id: u32) Error!Mesh {
    return cone(gpa, radius, radius, height, segs, op_id);
}

/// 圆台或圆锥，轴沿 Z，z ∈ [-h/2, h/2]。一端半径不超过 1e-9 时收成尖顶。
/// `segs` 限制在 3..128。面标签：side、bottom、top（尖顶端没有端面）。
pub fn cone(
    gpa: Allocator,
    r_bot: f64,
    r_top: f64,
    height: f64,
    segs_in: usize,
    op_id: u32,
) Error!Mesh {
    const segs = std.math.clamp(segs_in, 3, 128);
    if (!positive(height) or !std.math.isFinite(r_bot) or !std.math.isFinite(r_top) or
        r_bot < 0 or r_top < 0 or (r_top <= 1e-9 and r_bot <= 1e-9))
        return error.InvalidDimension;
    const hz = height * 0.5;
    const n: u32 = @intCast(segs);
    var m: Mesh = .empty;
    errdefer m.deinit(gpa);
    const side = try m.internTag(gpa, "side");

    if (r_top <= 1e-9 or r_bot <= 1e-9) {
        const apex_up = r_top <= 1e-9;
        const r = if (apex_up) r_bot else r_top;
        const z: f64 = if (apex_up) -hz else hz;
        try m.reserve(gpa, segs + 1, segs + 1, segs * 4);
        const apex = try m.addVert(gpa, .init(0, 0, if (apex_up) hz else -hz));
        for (0..segs) |i| {
            const a = 2.0 * pi * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(segs));
            _ = try m.addVert(gpa, .init(r * @cos(a), r * @sin(a), z));
        }
        for (0..n) |i_| {
            const i: u32 = @intCast(i_);
            const ri = 1 + i;
            const rj = 1 + (i + 1) % n;
            const tri: [3]u32 = if (apex_up) .{ ri, rj, apex } else .{ apex, rj, ri };
            _ = try m.addFace(gpa, &tri, op_id, side);
        }
        const cap = try m.internTag(gpa, if (apex_up) "bottom" else "top");
        _ = try m.addRingFace(gpa, 1, segs, 1, apex_up, op_id, cap);
        return m;
    }

    try m.reserve(gpa, segs * 2, segs + 2, segs * 6);
    for (0..segs) |i| {
        const a = 2.0 * pi * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(segs));
        const s = @sin(a);
        const c = @cos(a);
        _ = try m.addVert(gpa, .init(r_bot * c, r_bot * s, -hz));
        _ = try m.addVert(gpa, .init(r_top * c, r_top * s, hz));
    }
    for (0..n) |i_| {
        const i: u32 = @intCast(i_);
        const j = (i + 1) % n;
        _ = try m.addFace(gpa, &.{ 2 * i, 2 * j, 2 * j + 1, 2 * i + 1 }, op_id, side);
    }
    _ = try m.addRingFace(gpa, 0, segs, 2, true, op_id, try m.internTag(gpa, "bottom"));
    _ = try m.addRingFace(gpa, 1, segs, 2, false, op_id, try m.internTag(gpa, "top"));
    return m;
}

/// UV 球。`u_segs` 限制在 4..96，`v_segs` 限制在 3..48。面标签：surface。
pub fn sphere(gpa: Allocator, radius: f64, u_in: usize, v_in: usize, op_id: u32) Error!Mesh {
    if (!positive(radius)) return error.InvalidDimension;
    const us = std.math.clamp(u_in, 4, 96);
    const vs = std.math.clamp(v_in, 3, 48);
    const u: u32 = @intCast(us);
    const rings: u32 = @intCast(vs - 1);
    var m: Mesh = .empty;
    errdefer m.deinit(gpa);
    try m.reserve(gpa, 2 + rings * us, us * vs, us * (vs * 4));
    const south = try m.addVert(gpa, .init(0, 0, -radius));
    const north = try m.addVert(gpa, .init(0, 0, radius));
    for (1..vs) |iv| {
        const phi = -pi * 0.5 + pi * @as(f64, @floatFromInt(iv)) / @as(f64, @floatFromInt(vs));
        const sp = @sin(phi);
        const cp = @cos(phi);
        for (0..us) |iu| {
            const th = 2.0 * pi * @as(f64, @floatFromInt(iu)) / @as(f64, @floatFromInt(us));
            const p = Vec3.init(radius * cp * @cos(th), radius * cp * @sin(th), radius * sp);
            _ = try m.addVert(gpa, p);
        }
    }
    const surface = try m.internTag(gpa, "surface");
    const at = struct {
        fn f(ring: u32, iu: u32, uu: u32) u32 {
            return 2 + ring * uu + iu;
        }
    }.f;
    for (0..u) |iu_| {
        const iu: u32 = @intCast(iu_);
        _ = try m.addFace(gpa, &.{ south, at(0, (iu + 1) % u, u), at(0, iu, u) }, op_id, surface);
    }
    for (0..rings - 1) |ir_| {
        const ir: u32 = @intCast(ir_);
        for (0..u) |iu_| {
            const iu: u32 = @intCast(iu_);
            const j = (iu + 1) % u;
            const q = [4]u32{ at(ir, iu, u), at(ir, j, u), at(ir + 1, j, u), at(ir + 1, iu, u) };
            _ = try m.addFace(gpa, &q, op_id, surface);
        }
    }
    const last = rings - 1;
    for (0..u) |iu_| {
        const iu: u32 = @intCast(iu_);
        const tri = [3]u32{ north, at(last, iu, u), at(last, (iu + 1) % u, u) };
        _ = try m.addFace(gpa, &tri, op_id, surface);
    }
    return m;
}

/// 圆环，位于 XY 平面。`major_segs` 限制在 6..96，`minor_segs` 限制在 4..48。面标签：surface。
pub fn torus(
    gpa: Allocator,
    major_r: f64,
    minor_r: f64,
    major_in: usize,
    minor_in: usize,
    op_id: u32,
) Error!Mesh {
    if (!positive(major_r) or !positive(minor_r)) return error.InvalidDimension;
    const ms = std.math.clamp(major_in, 6, 96);
    const ns = std.math.clamp(minor_in, 4, 48);
    const mj: u32 = @intCast(ms);
    const mn: u32 = @intCast(ns);
    var m: Mesh = .empty;
    errdefer m.deinit(gpa);
    try m.reserve(gpa, ms * ns, ms * ns, ms * ns * 4);
    for (0..ms) |i| {
        const a = 2.0 * pi * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(ms));
        const su = @sin(a);
        const cu = @cos(a);
        for (0..ns) |j| {
            const b = 2.0 * pi * @as(f64, @floatFromInt(j)) / @as(f64, @floatFromInt(ns));
            const r = major_r + minor_r * @cos(b);
            _ = try m.addVert(gpa, .init(r * cu, r * su, minor_r * @sin(b)));
        }
    }
    const surface = try m.internTag(gpa, "surface");
    for (0..mj) |i_| {
        const i: u32 = @intCast(i_);
        const ni = (i + 1) % mj;
        for (0..mn) |j_| {
            const j: u32 = @intCast(j_);
            const nj = (j + 1) % mn;
            const q = [4]u32{ i * mn + j, ni * mn + j, ni * mn + nj, i * mn + nj };
            _ = try m.addFace(gpa, &q, op_id, surface);
        }
    }
    try ensureOutward(gpa, &m);
    return m;
}

/// 空心圆管，轴沿 Z，z ∈ [-h/2, h/2]，不用布尔运算，亏格为 1。
/// `segs` 限制在 6..128。面标签：side（外壁）、bore（内孔）、top、bottom。
pub fn pipe(
    gpa: Allocator,
    r_out: f64,
    r_in: f64,
    height: f64,
    segs_in: usize,
    op_id: u32,
) Error!Mesh {
    if (r_out <= 1e-6 or r_in <= 1e-6 or r_in >= r_out - 1e-6 or !std.math.isFinite(r_out) or
        height <= 1e-6 or !std.math.isFinite(height))
        return error.InvalidDimension;
    const segs = std.math.clamp(segs_in, 6, 128);
    const n: u32 = @intCast(segs);
    const hz = height * 0.5;
    var m: Mesh = .empty;
    errdefer m.deinit(gpa);
    try m.reserve(gpa, segs * 4, segs * 4, segs * 16);
    for (0..segs) |i| {
        const a = 2.0 * pi * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(segs));
        const s = @sin(a);
        const c = @cos(a);
        _ = try m.addVert(gpa, .init(r_out * c, r_out * s, -hz));
        _ = try m.addVert(gpa, .init(r_out * c, r_out * s, hz));
        _ = try m.addVert(gpa, .init(r_in * c, r_in * s, -hz));
        _ = try m.addVert(gpa, .init(r_in * c, r_in * s, hz));
    }
    const side = try m.internTag(gpa, "side");
    const bore = try m.internTag(gpa, "bore");
    const top = try m.internTag(gpa, "top");
    const bottom = try m.internTag(gpa, "bottom");
    for (0..n) |i_| {
        const i: u32 = @intCast(i_);
        const j = (i + 1) % n;
        const ob_i = 4 * i;
        const ob_j = 4 * j;
        _ = try m.addFace(gpa, &.{ ob_i, ob_j, ob_j + 1, ob_i + 1 }, op_id, side);
        _ = try m.addFace(gpa, &.{ ob_j + 2, ob_i + 2, ob_i + 3, ob_j + 3 }, op_id, bore);
        _ = try m.addFace(gpa, &.{ ob_i + 1, ob_j + 1, ob_j + 3, ob_i + 3 }, op_id, top);
        _ = try m.addFace(gpa, &.{ ob_j, ob_i, ob_i + 2, ob_j + 2 }, op_id, bottom);
    }
    try ensureOutward(gpa, &m);
    return m;
}

/// 有向体积为负时翻转所有面，使外法线朝外。
fn ensureOutward(gpa: Allocator, m: *Mesh) Allocator.Error!void {
    var tri: forma_mesh.Triangulator = .empty;
    defer tri.deinit(gpa);
    if (try tri.signedVolume(gpa, m) < 0) m.flipWinding();
}

const testing = std.testing;
const Invariants = forma_mesh.Invariants;

fn expectSolid(gpa: Allocator, m: *const Mesh, genus: i64) !Invariants {
    var inv = try Invariants.compute(gpa, m);
    errdefer inv.deinit(gpa);
    try testing.expect(inv.isValidSolid());
    try testing.expectEqual(genus, inv.genus);
    try testing.expectEqual(@as(usize, 1), inv.components);
    return inv;
}

test "box has exact volume, bounds and one tag per side" {
    const gpa = testing.allocator;
    var m = try box(gpa, 4, 2, 0.5, 1);
    defer m.deinit(gpa);
    var inv = try expectSolid(gpa, &m, 0);
    defer inv.deinit(gpa);
    try testing.expectEqual(@as(usize, 8), inv.verts);
    try testing.expectApproxEqAbs(@as(f64, 4), inv.volume, 1e-12);
    try testing.expectEqual([3]f64{ 4, 2, 0.5 }, inv.size);
    try testing.expectEqual(@as(usize, 6), inv.tags.len);
    for (inv.tags) |t| try testing.expectEqual(@as(usize, 1), t.count);
}

test "cylinder volume equals its inscribed prism" {
    const gpa = testing.allocator;
    var m = try cylinder(gpa, 1, 2, 32, 1);
    defer m.deinit(gpa);
    var inv = try expectSolid(gpa, &m, 0);
    defer inv.deinit(gpa);
    const n: f64 = 32;
    const expected = 0.5 * n * @sin(2 * pi / n) * 2;
    try testing.expectApproxEqRel(expected, inv.volume, 1e-12);
}

test "cone with a pointed top is a closed solid with one cap" {
    const gpa = testing.allocator;
    var m = try cone(gpa, 1, 0, 3, 16, 1);
    defer m.deinit(gpa);
    var inv = try expectSolid(gpa, &m, 0);
    defer inv.deinit(gpa);
    try testing.expectEqual(@as(usize, 17), inv.faces);
    const base: f64 = 0.5 * 16 * @sin(2 * pi / 16.0);
    try testing.expectApproxEqRel(base * 3.0 / 3.0, inv.volume, 1e-12);
}

test "torus and pipe have one hole" {
    const gpa = testing.allocator;
    var t = try torus(gpa, 2, 0.5, 24, 12, 1);
    defer t.deinit(gpa);
    var ti = try expectSolid(gpa, &t, 1);
    defer ti.deinit(gpa);
    var p = try pipe(gpa, 1, 0.5, 2, 8, 1);
    defer p.deinit(gpa);
    var pi_ = try expectSolid(gpa, &p, 1);
    defer pi_.deinit(gpa);
    try testing.expectEqual(@as(usize, 32), pi_.verts);
    try testing.expectEqualStrings("bore", pi_.tags[0].name);
    try testing.expectEqual(@as(usize, 8), pi_.tags[0].count);
}

test "sphere is a watertight solid inside its bounding radius" {
    const gpa = testing.allocator;
    var m = try sphere(gpa, 1, 32, 16, 1);
    defer m.deinit(gpa);
    var inv = try expectSolid(gpa, &m, 0);
    defer inv.deinit(gpa);
    try testing.expect(inv.volume < 4.0 / 3.0 * pi and inv.volume > 3.9);
}

test "segment counts are clamped to the documented range" {
    const gpa = testing.allocator;
    var hi = try cylinder(gpa, 1, 1, 1000, 1);
    defer hi.deinit(gpa);
    try testing.expectEqual(@as(usize, 256), hi.verts.items.len);
    var lo = try cylinder(gpa, 1, 1, 1, 1);
    defer lo.deinit(gpa);
    try testing.expectEqual(@as(usize, 6), lo.verts.items.len);
}

test "invalid dimensions are rejected" {
    const gpa = testing.allocator;
    try testing.expectError(error.InvalidDimension, box(gpa, 0, 1, 1, 1));
    try testing.expectError(error.InvalidDimension, box(gpa, std.math.nan(f64), 1, 1, 1));
    try testing.expectError(error.InvalidDimension, cone(gpa, 0, 0, 1, 8, 1));
    try testing.expectError(error.InvalidDimension, cone(gpa, -1, 1, 1, 8, 1));
    try testing.expectError(error.InvalidDimension, sphere(gpa, -1, 8, 8, 1));
    try testing.expectError(error.InvalidDimension, pipe(gpa, 1, 1, 1, 8, 1));
}

fn buildAll(gpa: Allocator) !void {
    var a = try pipe(gpa, 1, 0.5, 1, 6, 1);
    a.deinit(gpa);
    var b = try torus(gpa, 2, 0.5, 6, 4, 1);
    b.deinit(gpa);
    var c = try cone(gpa, 0, 1, 1, 3, 1);
    c.deinit(gpa);
}

test "allocation failures in constructors leak nothing" {
    try testing.checkAllAllocationFailures(testing.allocator, buildAll, .{});
}
