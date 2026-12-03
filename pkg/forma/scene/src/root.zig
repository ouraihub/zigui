//! zigui_forma_scene：forma 的事务场景。命名零件、检查点、撤销、strict 校验和观测文字。
//! 依赖 `zigui_forma_mesh`。

pub const Scene = @import("Scene.zig");
pub const Part = @import("Part.zig");
pub const Diagnostic = @import("Diagnostic.zig");
pub const Observation = Scene.Observation;
pub const PartStats = Scene.PartStats;

test {
    @import("std").testing.refAllDecls(@This());
    _ = @import("scene_test.zig");
}
