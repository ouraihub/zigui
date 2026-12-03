//! PBR 材质。存放在 `Mesh.materials`，面经 `Face.mat_id` 引用。

const std = @import("std");
const Material = @This();

/// 材质名。在网格里时归网格所有；作参数传入时由调用方保证在调用期间有效。
name: []const u8,
/// 线性 RGBA。
color: [4]f32,
metallic: f32,
roughness: f32,

pub const default: Material = .{
    .name = "default",
    .color = .{ 0.78, 0.80, 0.84, 1.0 },
    .metallic = 0.1,
    .roughness = 0.55,
};

/// 名称和全部参数都相同时相等。
pub fn eql(a: Material, b: Material) bool {
    return std.mem.eql(u8, a.name, b.name) and
        std.mem.eql(f32, &a.color, &b.color) and
        a.metallic == b.metallic and a.roughness == b.roughness;
}
