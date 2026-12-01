//! The ui package's scene tests: layout, interaction and pixels, through the public API.
test {
    _ = @import("layout_test.zig");
    _ = @import("layout_flex_test.zig");
    _ = @import("layout_scroll_test.zig");
    _ = @import("interaction_test.zig");
    _ = @import("raster_test.zig");
    _ = @import("paint_test.zig");
    _ = @import("tester_test.zig");
    _ = @import("controls_test.zig");
    _ = @import("text_field_test.zig");
    _ = @import("text_field_linked_test.zig");
    _ = @import("containers_test.zig");
    _ = @import("select_test.zig");
    _ = @import("svg_icon_test.zig");
}
