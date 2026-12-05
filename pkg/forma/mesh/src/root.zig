//! zigui_forma_mesh：forma 的三维网格数据层。向量、包围盒、多边形网格、材质、三角化、
//! 网格检查和与参照引擎一致的数字格式化。只依赖 `std`。

pub const math = @import("math.zig");
pub const Vec3 = math.Vec3;
pub const Aabb = math.Aabb;
pub const Mesh = @import("Mesh.zig");
pub const Material = @import("Material.zig");
pub const Triangulator = @import("Triangulator.zig");
pub const Invariants = @import("Invariants.zig");
pub const components = @import("components.zig");
/// Triangle intersection checks for mesh consumers.
pub const intersections = @import("intersections.zig");
pub const spatial = @import("spatial.zig");
pub const decimal = @import("decimal.zig");

test {
    @import("std").testing.refAllDecls(@This());
    _ = @import("mesh_ops_test.zig");
}
