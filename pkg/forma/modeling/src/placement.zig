//! 按包围盒放置网格：沿一个轴对齐，或放到另一个零件上面。只平移，不改形状。

const std = @import("std");
const forma_mesh = @import("zigui_forma_mesh");

const Mesh = forma_mesh.Mesh;
const Vec3 = forma_mesh.Vec3;

pub const Axis = enum { x, y, z };

/// 对齐网格包围盒的哪个位置。
pub const Anchor = enum { min, center, max };

/// 沿 `axis` 平移网格，使其包围盒的 `anchor` 位置落在 `target`。没有顶点时不动。
pub fn alignTo(mesh: *Mesh, axis: Axis, anchor: Anchor, target: f64) void {
    const bb = mesh.aabb();
    if (!bb.isValid()) return;
    const lo, const hi = switch (axis) {
        .x => .{ bb.min.x, bb.max.x },
        .y => .{ bb.min.y, bb.max.y },
        .z => .{ bb.min.z, bb.max.z },
    };
    const cur = switch (anchor) {
        .min => lo,
        .max => hi,
        .center => 0.5 * (lo + hi),
    };
    const d = target - cur;
    mesh.translate(switch (axis) {
        .x => Vec3.init(d, 0, 0),
        .y => Vec3.init(0, d, 0),
        .z => Vec3.init(0, 0, d),
    });
}

/// 竖直平移网格，使其底面落在 `base` 顶面上方 `gap` 处。任一方没有顶点时不动。
pub fn placeOn(mesh: *Mesh, base: *const Mesh, gap: f64) void {
    const b = base.aabb();
    const m = mesh.aabb();
    if (!b.isValid() or !m.isValid()) return;
    mesh.translate(.init(0, 0, (b.max.z + gap) - m.min.z));
}

const primitives = @import("primitives.zig");
const testing = std.testing;

test "align moves only the chosen axis to the chosen anchor" {
    const gpa = testing.allocator;
    var m = try primitives.box(gpa, 2, 4, 6, 1);
    defer m.deinit(gpa);
    alignTo(&m, .y, .max, 10);
    var bb = m.aabb();
    try testing.expectEqual(@as(f64, 10), bb.max.y);
    try testing.expectEqual(@as(f64, -1), bb.min.x);
    alignTo(&m, .x, .center, 3);
    bb = m.aabb();
    try testing.expectEqual(@as(f64, 3), 0.5 * (bb.min.x + bb.max.x));
}

test "placeOn stacks a part on the base with a gap" {
    const gpa = testing.allocator;
    var base = try primitives.box(gpa, 1, 1, 2, 1);
    defer base.deinit(gpa);
    var top = try primitives.sphere(gpa, 0.5, 16, 12, 1);
    defer top.deinit(gpa);
    placeOn(&top, &base, 0.25);
    try testing.expectApproxEqAbs(@as(f64, 1.25), top.aabb().min.z, 1e-12);
}
