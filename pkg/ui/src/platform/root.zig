//! Platform implementations, chosen at compile time. Other OSes get theirs in P7 (X01-X03).
const builtin = @import("builtin");

const windows = builtin.os.tag == .windows;

pub const DirectWriteText = if (windows)
    @import("windows/dwrite.zig").DirectWriteText
else
    @compileError("DirectWrite is Windows only");

pub const Window = if (windows)
    @import("windows/window.zig").Window
else
    @compileError("the Win32 window is Windows only");
pub const WindowOptions = if (windows) @import("windows/window.zig").Options else void;
/// The Windows D3D11 driver selection and renderer.
pub const d3d11 = if (windows) @import("windows/d3d11.zig") else void;

test {
    if (windows) {
        _ = @import("windows/dwrite.zig");
        _ = @import("windows/translate.zig");
        _ = @import("windows/frameless.zig");
        _ = @import("windows/clipboard.zig");
        _ = @import("windows/ticker.zig");
        _ = @import("windows/ime.zig");
        _ = &@import("windows/file_dialog.zig").pick;
        _ = &@import("windows/window.zig").Window.pickPath;
    }
}
