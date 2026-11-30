//! The one primitive both renderers draw. Every field is in physical pixels and premultiplied
//! sRGB-encoded color; a GPU instance buffer takes the array as it is.
const std = @import("std");

pub const Kind = enum(u32) {
    /// A rectangle, its corners rounded by `radii`, filled with `color`, bordered
    /// `border_width` wide in `border_color`.
    quad,
    /// Coverage from the atlas: `uv` is the bitmap's x, y, w, h in texels; `rect` the same
    /// size at whole pixels.
    glyph,
    /// A Gaussian shadow of the rounded box `uv` (x, y, w, h), standard deviation
    /// `extra[0]`; `rect` bounds where it is drawn.
    shadow,
    /// A line from (`uv[0]`, `uv[1]`) to (`uv[2]`, `uv[3]`), `extra[0]` wide, its ends round;
    /// dashed when `extra[1]` (dash) is not 0, `extra[2]` the gap, `extra[3]` the phase.
    segment,
    /// A filled triangle with corners (`uv[0]`, `uv[1]`), (`uv[2]`, `uv[3]`),
    /// (`extra[0]`, `extra[1]`); `extra[2]` is a mask of the edges to smooth (1: a→b,
    /// 2: b→c, 4: c→a). Edges shared with a neighbor are left hard so they meet with no seam.
    triangle,
    /// `extra[0]` indexes the frame's borrowed images.
    image,
    /// Like `glyph`, with three horizontal texels per output pixel. `uv.zw` is in pixels.
    glyph_subpixel,
};

pub const Instance = extern struct {
    /// x, y, w, h: the pixels this instance may touch.
    rect: [4]f32,
    color: [4]f32,
    border_color: [4]f32 = .{ 0, 0, 0, 0 },
    /// Top left, top right, bottom right, bottom left.
    radii: [4]f32 = .{ 0, 0, 0, 0 },
    /// x0, y0, x1, y1: nothing outside is drawn.
    clip: [4]f32 = no_clip,
    uv: [4]f32 = .{ 0, 0, 0, 0 },
    extra: [4]f32 = .{ 0, 0, 0, 0 },
    border_width: f32 = 0,
    kind: Kind,
    /// The clip rectangle's corner radius.
    clip_radius: f32 = 0,
    _pad: f32 = 0,
};

pub const no_clip: [4]f32 = .{ -1e9, -1e9, 1e9, 1e9 };

comptime {
    std.debug.assert(@sizeOf(Instance) == 128);
}
