//! zigui_forma_mesh：forma 的三维网格数据层。向量、包围盒、多边形网格、三角化和网格检查。
//! 只依赖 `std`。

pub const math = @import("math.zig");
pub const Vec3 = math.Vec3;
pub const Aabb = math.Aabb;
pub const Mesh = @import("Mesh.zig");
pub const Triangulator = @import("Triangulator.zig");
pub const Invariants = @import("Invariants.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
