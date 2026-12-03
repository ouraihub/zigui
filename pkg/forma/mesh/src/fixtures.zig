//! 仅供本包测试使用的网格构造函数，不从 `root.zig` 导出。

const std = @import("std");
const Mesh = @import("Mesh.zig");
const Vec3 = @import("math.zig").Vec3;

/// 向 `m` 追加一个轴对齐、外法线朝外的盒子，6 个面都带 `tag`。
pub fn addBox(m: *Mesh, gpa: std.mem.Allocator, lo: Vec3, hi: Vec3, tag: []const u8) !void {
    const t = try m.internTag(gpa, tag);
    const b: u32 = @intCast(m.verts.items.len);
    for ([_]Vec3{
        .init(lo.x, lo.y, lo.z), .init(hi.x, lo.y, lo.z),
        .init(hi.x, hi.y, lo.z), .init(lo.x, hi.y, lo.z),
        .init(lo.x, lo.y, hi.z), .init(hi.x, lo.y, hi.z),
        .init(hi.x, hi.y, hi.z), .init(lo.x, hi.y, hi.z),
    }) |p| _ = try m.addVert(gpa, p);
    const faces = [_][4]u32{
        .{ 4, 5, 6, 7 }, .{ 0, 3, 2, 1 }, .{ 0, 1, 5, 4 },
        .{ 2, 3, 7, 6 }, .{ 3, 0, 4, 7 }, .{ 1, 2, 6, 5 },
    };
    for (faces) |f| _ = try m.addFace(gpa, &.{ b + f[0], b + f[1], b + f[2], b + f[3] }, 0, t);
}

/// 以原点为中心、尺寸为 `size` 的盒子。调用方 `deinit`。
pub fn box(gpa: std.mem.Allocator, size: Vec3) !Mesh {
    var m: Mesh = .empty;
    errdefer m.deinit(gpa);
    try addBox(&m, gpa, size.scale(-0.5), size.scale(0.5), "box");
    return m;
}
