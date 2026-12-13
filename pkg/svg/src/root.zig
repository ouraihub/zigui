//! A small SVG renderer for icons: paths and basic shapes, transforms, solid fills and
//! strokes, `currentColor`, opacity. No scripts, external references, text, images, filters
//! or gradients (`error.UnsupportedSvg`); masks and clip paths are drawn unclipped and flagged
//! with `Image.approximate`. Output matches `zigui_ui.Image`, without depending on it.
const document = @import("document.zig");
const values = @import("values.zig");

pub const Error = document.Error;
pub const Image = document.Image;
pub const Color = values.Color;
pub const render = document.render;
/// Fit the intrinsic aspect ratio inside a bounded raster surface.
pub const renderFitted = document.renderFitted;
pub const check = document.check;
pub const max_side = document.max_side;
pub const max_source_bytes = document.max_source_bytes;

test {
    _ = @import("xml.zig");
    _ = @import("values.zig");
    _ = @import("path.zig");
    _ = @import("raster.zig");
}
