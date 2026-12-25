// Adapted from Stateless 5.21.0 tests (Apache-2.0); see ../LICENSE.
//! Graph fixtures compare the public DOT export, never a test-side renderer.

comptime {
    _ = @import("dot.zig");
    _ = @import("mermaid.zig");
}
