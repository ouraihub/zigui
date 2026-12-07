//! zigui_forma_modeling：forma 的建模层。在 `zigui_forma_mesh` 之上生成和修改实体。
//! 基本体、放置、布尔运算、倒角、抽壳和阵列。

pub const primitives = @import("primitives.zig");
pub const placement = @import("placement.zig");
/// Boolean operations on closed meshes.
pub const boolean = @import("boolean.zig");
/// Edge profiles and bevel selectors.
pub const bevel = @import("bevel.zig");
/// Hollowing of closed solids.
pub const shell = @import("shell.zig");
/// Linear and radial repetition.
pub const pattern = @import("pattern.zig");
/// Radial screw threads with tapered runout.
pub const thread = @import("thread.zig");
/// Solids interpolating closed XY profiles at distinct elevations.
pub const loft = @import("loft.zig");
pub const profile_prims = @import("profile_prims.zig");
pub const face_features = @import("face_features.zig");
pub const mesh_transforms = @import("mesh_transforms.zig");
pub const surface_features = @import("surface_features.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
