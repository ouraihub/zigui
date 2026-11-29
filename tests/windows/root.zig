//! Windows-only tests: system fonts, hidden windows, UI Automation, and D3D11 readback.
test {
    _ = @import("dwrite_test.zig");
    _ = @import("window_test.zig");
    _ = @import("window_placement_test.zig");
    _ = @import("uia_test.zig");
    _ = @import("d3d11_tests.zig");
}
