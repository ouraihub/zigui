//! f64 三维向量与包围盒。纯值类型，不分配内存，结果确定。

const std = @import("std");

/// 三维 f64 向量（Z 轴向上，单位米）。按值传递。
pub const Vec3 = struct {
    x: f64,
    y: f64,
    z: f64,

    pub const zero: Vec3 = .{ .x = 0, .y = 0, .z = 0 };
    pub const unit_x: Vec3 = .{ .x = 1, .y = 0, .z = 0 };
    pub const unit_y: Vec3 = .{ .x = 0, .y = 1, .z = 0 };
    pub const unit_z: Vec3 = .{ .x = 0, .y = 0, .z = 1 };

    pub fn init(x: f64, y: f64, z: f64) Vec3 {
        return .{ .x = x, .y = y, .z = z };
    }

    pub fn splat(v: f64) Vec3 {
        return .{ .x = v, .y = v, .z = v };
    }

    pub fn toArray(a: Vec3) [3]f64 {
        return .{ a.x, a.y, a.z };
    }

    pub fn eql(a: Vec3, b: Vec3) bool {
        return a.x == b.x and a.y == b.y and a.z == b.z;
    }

    pub fn add(a: Vec3, b: Vec3) Vec3 {
        return .{ .x = a.x + b.x, .y = a.y + b.y, .z = a.z + b.z };
    }

    pub fn sub(a: Vec3, b: Vec3) Vec3 {
        return .{ .x = a.x - b.x, .y = a.y - b.y, .z = a.z - b.z };
    }

    pub fn scale(a: Vec3, s: f64) Vec3 {
        return .{ .x = a.x * s, .y = a.y * s, .z = a.z * s };
    }

    pub fn div(a: Vec3, s: f64) Vec3 {
        return .{ .x = a.x / s, .y = a.y / s, .z = a.z / s };
    }

    pub fn neg(a: Vec3) Vec3 {
        return .{ .x = -a.x, .y = -a.y, .z = -a.z };
    }

    pub fn dot(a: Vec3, b: Vec3) f64 {
        return a.x * b.x + a.y * b.y + a.z * b.z;
    }

    pub fn cross(a: Vec3, b: Vec3) Vec3 {
        return .{
            .x = a.y * b.z - a.z * b.y,
            .y = a.z * b.x - a.x * b.z,
            .z = a.x * b.y - a.y * b.x,
        };
    }

    pub fn lenSq(a: Vec3) f64 {
        return a.dot(a);
    }

    pub fn len(a: Vec3) f64 {
        return @sqrt(a.lenSq());
    }

    /// 单位化；长度不超过 1e-15 时返回零向量。
    pub fn normalized(a: Vec3) Vec3 {
        const l = a.len();
        return if (l > 1e-15) a.div(l) else zero;
    }

    pub fn lerp(a: Vec3, b: Vec3, t: f64) Vec3 {
        return a.add(b.sub(a).scale(t));
    }

    /// 逐分量最小值；某分量一侧为 NaN 时取另一侧。
    pub fn min(a: Vec3, b: Vec3) Vec3 {
        return .{ .x = @min(a.x, b.x), .y = @min(a.y, b.y), .z = @min(a.z, b.z) };
    }

    /// 逐分量最大值；NaN 规则同 `min`。
    pub fn max(a: Vec3, b: Vec3) Vec3 {
        return .{ .x = @max(a.x, b.x), .y = @max(a.y, b.y), .z = @max(a.z, b.z) };
    }

    pub fn isFinite(a: Vec3) bool {
        return std.math.isFinite(a.x) and std.math.isFinite(a.y) and std.math.isFinite(a.z);
    }

    pub fn rotateX(a: Vec3, rad: f64) Vec3 {
        const s = @sin(rad);
        const c = @cos(rad);
        return .{ .x = a.x, .y = a.y * c - a.z * s, .z = a.y * s + a.z * c };
    }

    pub fn rotateY(a: Vec3, rad: f64) Vec3 {
        const s = @sin(rad);
        const c = @cos(rad);
        return .{ .x = a.x * c + a.z * s, .y = a.y, .z = -a.x * s + a.z * c };
    }

    pub fn rotateZ(a: Vec3, rad: f64) Vec3 {
        const s = @sin(rad);
        const c = @cos(rad);
        return .{ .x = a.x * c - a.y * s, .y = a.x * s + a.y * c, .z = a.z };
    }

    /// 依次绕 X、Y、Z 轴旋转（角度制）。
    pub fn rotateEulerXyzDeg(a: Vec3, rx: f64, ry: f64, rz: f64) Vec3 {
        return a.rotateX(degToRad(rx)).rotateY(degToRad(ry)).rotateZ(degToRad(rz));
    }
};

/// 角度转弧度，固定用 `deg * (pi / 180)`，保证各平台结果一致。
pub fn degToRad(deg: f64) f64 {
    return deg * (std.math.pi / 180.0);
}

/// 轴对齐包围盒。`empty()` 是 min=+inf、max=-inf 的无效盒，`include` 后才有效。
pub const Aabb = struct {
    min: Vec3,
    max: Vec3,

    pub fn empty() Aabb {
        const inf = std.math.inf(f64);
        return .{ .min = Vec3.splat(inf), .max = Vec3.splat(-inf) };
    }

    pub fn include(self: *Aabb, p: Vec3) void {
        self.min = self.min.min(p);
        self.max = self.max.max(p);
    }

    pub fn isValid(self: Aabb) bool {
        return self.min.x <= self.max.x and self.min.y <= self.max.y and self.min.z <= self.max.z;
    }

    /// 尺寸；无效盒返回零向量。
    pub fn size(self: Aabb) Vec3 {
        return if (self.isValid()) self.max.sub(self.min) else Vec3.zero;
    }

    /// 中心；无效盒返回零向量。
    pub fn center(self: Aabb) Vec3 {
        return if (self.isValid()) self.min.add(self.max).scale(0.5) else Vec3.zero;
    }

    pub fn overlaps(self: Aabb, other: Aabb, eps: f64) bool {
        return self.min.x <= other.max.x + eps and self.max.x >= other.min.x - eps and
            self.min.y <= other.max.y + eps and self.max.y >= other.min.y - eps and
            self.min.z <= other.max.z + eps and self.max.z >= other.min.z - eps;
    }
};

const expect = std.testing.expect;
const expectApprox = std.testing.expectApproxEqAbs;

test "cross follows the right-hand rule and is orthogonal" {
    const c = Vec3.unit_x.cross(Vec3.unit_y);
    try expect(c.eql(Vec3.unit_z));
    const a = Vec3.init(1, 2, 3);
    const b = Vec3.init(-4, 0.5, 2);
    const n = a.cross(b);
    try expectApprox(@as(f64, 0), n.dot(a), 1e-12);
    try expectApprox(@as(f64, 0), n.dot(b), 1e-12);
}

test "normalized keeps zero vector at zero" {
    try expect(Vec3.zero.normalized().eql(Vec3.zero));
    try expectApprox(@as(f64, 1), Vec3.init(3, 4, 12).normalized().len(), 1e-15);
}

test "euler rotation applies X then Y then Z" {
    // X 绕 Y 转 90 度变成 -Z；再绕 Z 转 90 度保持 -Z。
    const r = Vec3.unit_x.rotateEulerXyzDeg(0, 90, 90);
    try expectApprox(@as(f64, 0), r.x, 1e-12);
    try expectApprox(@as(f64, 0), r.y, 1e-12);
    try expectApprox(@as(f64, -1), r.z, 1e-12);
}

test "aabb starts invalid and ignores NaN components" {
    var bb = Aabb.empty();
    try expect(!bb.isValid());
    try expect(bb.size().eql(Vec3.zero));
    bb.include(Vec3.init(1, -2, 3));
    bb.include(Vec3.init(std.math.nan(f64), 5, -1));
    try expect(bb.isValid());
    try expect(bb.min.eql(Vec3.init(1, -2, -1)));
    try expect(bb.max.eql(Vec3.init(1, 5, 3)));
}
