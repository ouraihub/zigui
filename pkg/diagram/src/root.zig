//! Passive Mermaid flowcharts. The host owns source, arena, measurements and painting.
//! Adapted from zigui/app/autocode/shell/editor; no UI or application dependencies.
//! Imported with its tests from zig-kit/src/diagram at 37c1dfe9a1348b93548a8e25d6d13bbe21888688.
pub const mermaid = @import("mermaid.zig");
pub const layout = @import("layout.zig");

test {
    _ = @import("mermaid_test.zig");
    _ = @import("layout_test.zig");
}
