//! 把单个多边形面拆成三角形：三角形原样返回，四边形沿较短对角线切，
//! 其他多边形投影到面所在平面后做耳切；耳切走不下去时退回扇形。
//! 持有可复用的输出和临时缓冲，适合在循环里对多个面反复调用。

const std = @import("std");
const math = @import("math.zig");
const Mesh = @import("Mesh.zig");

const Allocator = std.mem.Allocator;
const Vec3 = math.Vec3;
const Triangulator = @This();

/// 三角形的三个顶点索引，环绕方向与原面一致。
pub const Tri = [3]u32;

/// 内部字段：输出缓冲。
tris: std.ArrayList(Tri) = .empty,
/// 内部字段：耳切时剩余的多边形顶点。
poly: std.ArrayList(u32) = .empty,

pub const empty: Triangulator = .{};

pub fn deinit(self: *Triangulator, gpa: Allocator) void {
    self.tris.deinit(gpa);
    self.poly.deinit(gpa);
    self.* = undefined;
}

/// 三角化 `mesh` 的第 `fi` 个面。返回的切片属于本对象，下一次 `run` 或 `deinit` 后失效。
/// 少于 3 个角点、或法线退化的多边形返回空切片。
pub fn run(
    self: *Triangulator,
    gpa: Allocator,
    mesh: *const Mesh,
    fi: usize,
) Allocator.Error![]const Tri {
    self.tris.clearRetainingCapacity();
    const fv = mesh.faceCorners(fi);
    const n = fv.len;
    if (n < 3) return self.tris.items;
    try self.tris.ensureTotalCapacity(gpa, n - 2);
    if (n == 3) {
        self.tris.appendAssumeCapacity(.{ fv[0], fv[1], fv[2] });
        return self.tris.items;
    }
    const verts = mesh.verts.items;
    if (n == 4) {
        const d02 = verts[fv[0]].sub(verts[fv[2]]).lenSq();
        const d13 = verts[fv[1]].sub(verts[fv[3]]).lenSq();
        // A stitched edge can give a quad three collinear corners. Its shorter
        // diagonal may isolate a zero-area triangle despite roundoff in the vertices.
        const a, const b, const c, const d = .{ verts[fv[0]], verts[fv[1]], verts[fv[2]], verts[fv[3]] };
        const area02 = @min(b.sub(a).cross(c.sub(a)).len(), c.sub(a).cross(d.sub(a)).len());
        const area13 = @min(c.sub(b).cross(d.sub(b)).len(), d.sub(b).cross(a.sub(b)).len());
        const area_tol = @max(d02, d13) * 1e-12;
        if (if (@min(area02, area13) <= area_tol and area02 != area13) area02 > area13 else d02 <= d13) {
            self.tris.appendAssumeCapacity(.{ fv[0], fv[1], fv[2] });
            self.tris.appendAssumeCapacity(.{ fv[0], fv[2], fv[3] });
        } else {
            self.tris.appendAssumeCapacity(.{ fv[1], fv[2], fv[3] });
            self.tris.appendAssumeCapacity(.{ fv[1], fv[3], fv[0] });
        }
        return self.tris.items;
    }

    const normal = mesh.faceNormal(fi);
    if (normal.lenSq() < 1e-18) return self.tris.items;
    const u = (if (@abs(normal.x) < 0.9) normal.cross(Vec3.unit_x) else normal.cross(Vec3.unit_y))
        .normalized();
    const plane: Plane = .{ .origin = verts[fv[0]], .u = u, .v = normal.cross(u).normalized() };

    self.poly.clearRetainingCapacity();
    try self.poly.appendSlice(gpa, fv);
    var guard = n * n + 10;
    while (self.poly.items.len > 3 and guard > 0) {
        guard -= 1;
        if (self.clipOneEar(verts, plane)) continue;
        const p = self.poly.items;
        for (1..p.len - 1) |i| self.tris.appendAssumeCapacity(.{ p[0], p[i], p[i + 1] });
        self.poly.clearRetainingCapacity();
        break;
    }
    if (self.poly.items.len == 3) {
        const p = self.poly.items;
        self.tris.appendAssumeCapacity(.{ p[0], p[1], p[2] });
    }
    return self.tris.items;
}

/// 找到第一个凸且内部没有其他顶点的角，输出它并从多边形删去。没有可切的耳时返回 false。
fn clipOneEar(self: *Triangulator, verts: []const Vec3, plane: Plane) bool {
    const p = self.poly.items;
    const m = p.len;
    for (0..m) |i| {
        const prev = p[(i + m - 1) % m];
        const curr = p[i];
        const next = p[(i + 1) % m];
        const a = plane.project(verts[prev]);
        const b = plane.project(verts[curr]);
        const c = plane.project(verts[next]);
        const cross = (b[0] - a[0]) * (c[1] - a[1]) - (b[1] - a[1]) * (c[0] - a[0]);
        if (cross <= 1e-12) continue;
        const blocked = for (p) |vj| {
            if (vj == prev or vj == curr or vj == next) continue;
            if (pointInTri(plane.project(verts[vj]), a, b, c)) break true;
        } else false;
        if (blocked) continue;
        self.tris.appendAssumeCapacity(.{ prev, curr, next });
        _ = self.poly.orderedRemove(i);
        return true;
    }
    return false;
}

const Plane = struct {
    origin: Vec3,
    u: Vec3,
    v: Vec3,

    fn project(self: Plane, p: Vec3) [2]f64 {
        const d = p.sub(self.origin);
        return .{ d.dot(self.u), d.dot(self.v) };
    }
};

fn pointInTri(p: [2]f64, a: [2]f64, b: [2]f64, c: [2]f64) bool {
    const s1 = (b[0] - a[0]) * (p[1] - a[1]) - (b[1] - a[1]) * (p[0] - a[0]);
    const s2 = (c[0] - b[0]) * (p[1] - b[1]) - (c[1] - b[1]) * (p[0] - b[0]);
    const s3 = (a[0] - c[0]) * (p[1] - c[1]) - (a[1] - c[1]) * (p[0] - c[0]);
    return s1 >= -1e-12 and s2 >= -1e-12 and s3 >= -1e-12;
}

/// 网格的有向体积（外法线朝外时为正）。
pub fn signedVolume(self: *Triangulator, gpa: Allocator, mesh: *const Mesh) Allocator.Error!f64 {
    const verts = mesh.verts.items;
    var vol6: f64 = 0;
    for (0..mesh.faces.items.len) |fi| {
        for (try self.run(gpa, mesh, fi)) |t| {
            vol6 += verts[t[0]].dot(verts[t[1]].cross(verts[t[2]]));
        }
    }
    return vol6 / 6.0;
}

const testing = std.testing;
const fixtures = @import("fixtures.zig");

fn triArea2d(verts: []const Vec3, t: Tri) f64 {
    const a = verts[t[0]];
    const b = verts[t[1]];
    const c = verts[t[2]];
    return 0.5 * ((b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x));
}

test "concave L-shaped face is split into ears that stay inside the polygon" {
    const gpa = testing.allocator;
    var m: Mesh = .empty;
    defer m.deinit(gpa);
    // 逆时针的 L 形：2x2 正方形去掉右上角 1x1。
    const pts = [_][2]f64{ .{ 0, 0 }, .{ 2, 0 }, .{ 2, 1 }, .{ 1, 1 }, .{ 1, 2 }, .{ 0, 2 } };
    for (pts) |p| _ = try m.addVert(gpa, .init(p[0], p[1], 0));
    const fi = try m.addFace(gpa, &.{ 0, 1, 2, 3, 4, 5 }, 0, null);

    var tri: Triangulator = .empty;
    defer tri.deinit(gpa);
    const out = try tri.run(gpa, &m, fi);
    try testing.expectEqual(@as(usize, 4), out.len);
    var total: f64 = 0;
    for (out) |t| {
        const area = triArea2d(m.verts.items, t);
        try testing.expect(area > 0);
        total += area;
        const a = m.verts.items[t[0]];
        const b = m.verts.items[t[1]];
        const c = m.verts.items[t[2]];
        const cx = (a.x + b.x + c.x) / 3;
        const cy = (a.y + b.y + c.y) / 3;
        try testing.expect(!(cx > 1 and cy > 1));
    }
    try testing.expectApproxEqAbs(@as(f64, 3), total, 1e-12);
}

test "quad is split along its shorter diagonal" {
    const gpa = testing.allocator;
    var m: Mesh = .empty;
    defer m.deinit(gpa);
    // 菱形：0-2 对角线长 4，1-3 对角线长 2。
    const pts = [_][2]f64{ .{ -2, 0 }, .{ 0, -1 }, .{ 2, 0 }, .{ 0, 1 } };
    for (pts) |p| _ = try m.addVert(gpa, .init(p[0], p[1], 0));
    const fi = try m.addFace(gpa, &.{ 0, 1, 2, 3 }, 0, null);
    var tri: Triangulator = .empty;
    defer tri.deinit(gpa);
    const out = try tri.run(gpa, &m, fi);
    try testing.expectEqualSlices(Tri, &.{ .{ 1, 2, 3 }, .{ 1, 3, 0 } }, out);
}

test "quad avoids a shorter diagonal that isolates collinear corners" {
    const gpa = testing.allocator;
    var m: Mesh = .empty;
    defer m.deinit(gpa);
    const pts = [_][2]f64{ .{ 0, 0 }, .{ 2, 0 }, .{ 1, 2 }, .{ 0.5, 1 + 1e-16 } };
    for (pts) |p| _ = try m.addVert(gpa, .init(p[0], p[1], 0));
    const fi = try m.addFace(gpa, &.{ 0, 1, 2, 3 }, 0, null);
    var tri: Triangulator = .empty;
    defer tri.deinit(gpa);
    const out = try tri.run(gpa, &m, fi);
    try testing.expectEqual(@as(usize, 2), out.len);
    for (out) |t| try testing.expect(triArea2d(m.verts.items, t) > 0.1);
}

test "box volume is positive and flips sign with winding" {
    const gpa = testing.allocator;
    var m = try fixtures.box(gpa, .init(2, 3, 4));
    defer m.deinit(gpa);
    var tri: Triangulator = .empty;
    defer tri.deinit(gpa);
    try testing.expectApproxEqAbs(@as(f64, 24), try tri.signedVolume(gpa, &m), 1e-12);
    m.flipWinding();
    try testing.expectApproxEqAbs(@as(f64, -24), try tri.signedVolume(gpa, &m), 1e-12);
}
