//! Platform implementations, chosen at compile time. Other OSes get theirs in P7 (X01-X03).
const builtin = @import("builtin");

const windows = builtin.os.tag == .windows;

pub const DirectWriteText = if (windows)
    @import("windows/text/dwrite.zig").DirectWriteText
else
    @compileError("DirectWrite is Windows only");

pub const Window = if (windows)
    @import("windows/window/window.zig").Window
else
    @compileError("the Win32 window is Windows only");
pub const WindowOptions = if (windows) @import("windows/window/window.zig").Options else void;
/// The Windows D3D11 driver selection and renderer.
pub const d3d11 = if (windows) @import("windows/render/d3d11.zig") else void;

test {
    if (windows) {
        _ = @import("windows/text/dwrite.zig");
        _ = @import("windows/input/translate.zig");
        _ = @import("windows/window/frameless.zig");
        _ = @import("windows/input/clipboard.zig");
        _ = @import("windows/window/ticker.zig");
        _ = @import("windows/input/ime.zig");
        _ = &@import("windows/system/file_dialog.zig").pick;
        _ = &@import("windows/window/window.zig").Window.pickPath;
    }
}
