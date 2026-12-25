//! Registers the process's Win32 window class on the UI thread.
const std = @import("std");
const w = @import("../system/win32.zig");

pub const name = std.unicode.utf8ToUtf16LeStringLiteral("zigui.window");
var registered = false;

pub fn register(inst: ?w.HINSTANCE, proc: w.WndProc) error{WindowCreateFailed}!void {
    if (registered) return;
    const wc: w.WNDCLASSEXW = .{
        .style = w.CS_HREDRAW | w.CS_VREDRAW | w.CS_DBLCLKS,
        .lpfnWndProc = proc,
        .hInstance = inst,
        // Optional executable resource. Windows derives the small icon from the same group.
        .hIcon = if (inst != null)
            w.LoadIconW(inst, std.unicode.utf8ToUtf16LeStringLiteral("ZIGUI_APP_ICON"))
        else
            null,
        .hCursor = w.LoadCursorW(null, w.IDC_ARROW),
        .lpszClassName = name,
    };
    if (w.RegisterClassExW(&wc) == 0) return error.WindowCreateFailed;
    registered = true;
}

/// Converts a title into the caller's buffer, truncating at a UTF-8 boundary.
pub fn utf16z(buf: []u16, str: []const u8) [*:0]const u16 {
    var end = @min(str.len, buf.len - 1);
    while (end > 0 and end < str.len and (str[end] & 0xc0) == 0x80) end -= 1;
    const n = std.unicode.utf8ToUtf16Le(buf[0 .. buf.len - 1], str[0..end]) catch 0;
    buf[n] = 0;
    return buf[0..n :0];
}
