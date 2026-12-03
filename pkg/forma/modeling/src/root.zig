//! zigui_forma_modeling：forma 的建模层。在 `zigui_forma_mesh` 之上生成和修改实体。
//! 目前提供基本体和按包围盒放置；布尔、倒角、抽壳等操作后续加入。

pub const primitives = @import("primitives.zig");
pub const placement = @import("placement.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
