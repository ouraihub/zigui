//! Win32 class procedure and per-HWND IME routing for a thread's message queue.
const std = @import("std");
const w = @import("../system/win32.zig");
const window_class = @import("class.zig");

/// Bind the class callback to the window's private message handler.
pub fn Dispatch(
    comptime Window: type,
    comptime handle: fn (*Window, u32, w.WPARAM, w.LPARAM) ?w.LRESULT,
) type {
    return struct {
        /// Dispatch through the target's IME, falling back to the pumping window.
        pub fn dispatch(self: *Window, msg: *const w.MSG) void {
            const target = messageWindow(msg) orelse self;
            target.ime.dispatch(target.hwnd, msg);
        }

        /// Store the borrowed Window only for the lifetime of this HWND.
        pub fn wndProc(
            hwnd: w.HWND,
            msg: u32,
            wp: w.WPARAM,
            lp: w.LPARAM,
        ) callconv(.winapi) w.LRESULT {
            if (msg == w.WM_NCCREATE) {
                const cs: *const w.CREATESTRUCTW = @ptrFromInt(@as(usize, @bitCast(lp)));
                const ptr: isize = @bitCast(@intFromPtr(cs.lpCreateParams));
                _ = w.SetWindowLongPtrW(hwnd, w.GWLP_USERDATA, ptr);
            } else if (msg == w.WM_NCDESTROY) {
                _ = w.SetWindowLongPtrW(hwnd, w.GWLP_USERDATA, 0);
            } else if (windowOf(hwnd)) |self| {
                // Defer to Windows until CreateWindowExW returns and the HWND is bound.
                if (self.ready) if (handle(self, msg, wp, lp)) |r| return r;
            }
            return w.DefWindowProcW(hwnd, msg, wp, lp);
        }

        fn messageWindow(msg: *const w.MSG) ?*Window {
            const hwnd = msg.hwnd orelse return null;
            // User data from system dialogs or another window class is not a Window pointer.
            var name: [32]u16 = undefined;
            const len = w.GetClassNameW(hwnd, &name, name.len);
            if (len <= 0) return null;
            const expected = window_class.name[0..window_class.name.len];
            if (!std.mem.eql(u16, name[0..@intCast(len)], expected)) return null;
            return windowOf(hwnd);
        }

        fn windowOf(hwnd: w.HWND) ?*Window {
            const v = w.GetWindowLongPtrW(hwnd, w.GWLP_USERDATA);
            if (v == 0) return null;
            return @ptrFromInt(@as(usize, @bitCast(v)));
        }
    };
}
