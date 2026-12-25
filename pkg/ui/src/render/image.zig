//! Borrowed premultiplied BGRA8 pixels, in row-major 0xAARRGGBB words.

/// Matches the D3D11 texture dimension limit.
pub const max_side = 16384;

pub const Image = struct {
    w: u32,
    h: u32,
    pixels: []const u32,

    /// Checks shape before either renderer indexes the borrowed pixels.
    pub fn valid(self: Image) bool {
        if (self.w == 0 or self.h == 0 or self.w > max_side or self.h > max_side) return false;
        return @as(u64, self.w) * self.h == self.pixels.len;
    }
};
