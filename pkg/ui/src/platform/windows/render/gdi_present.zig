//! Displays an already rasterized BGRA pixmap in a Win32 paint device context.
const w = @import("../system/win32.zig");
const Pixmap = @import("../../../render/png.zig").Pixmap;

/// Borrows the DC and pixels for the duration of the blit.
pub fn blit(dc: w.HDC, pm: *const Pixmap) bool {
    const width: i32 = @intCast(pm.w);
    const height: i32 = @intCast(pm.h);
    const info: w.BITMAPINFO = .{ .bmiHeader = .{ .biWidth = width, .biHeight = -height } };
    const mode = w.DIB_RGB_COLORS;
    const lines = w.StretchDIBits(dc, 0, 0, width, height, 0, 0, width, height, pm.data.ptr, &info, mode, w.SRCCOPY);
    return lines != 0 and lines != -1;
}
