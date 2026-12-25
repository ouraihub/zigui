//! Initial Win32 window geometry and owned-window positioning in physical pixels.
const std = @import("std");
const w = @import("../system/win32.zig");
const Size = @import("../../../core/types.zig").Size;

/// Owner and monitor geometry sampled once, before the new window is shown.
pub const OwnedPlacement = struct {
    owner: w.RECT,
    work: w.RECT,

    /// Finds the owner and its monitor work area before creating the child.
    pub fn forOwner(owner: ?w.HWND) ?OwnedPlacement {
        const hwnd = owner orelse return null;
        const monitor = w.MonitorFromWindow(hwnd, w.MONITOR_DEFAULTTONEAREST) orelse return null;
        var info: w.MONITORINFO = .{};
        var bounds: w.RECT = undefined;
        if (w.GetMonitorInfoW(monitor, &info) == 0 or w.GetWindowRect(hwnd, &bounds) == 0) return null;
        return .{ .owner = bounds, .work = info.rcWork };
    }

    /// Creates the hidden HWND on the target monitor to get its DPI immediately.
    pub fn seed(p: OwnedPlacement) w.POINT {
        return .{
            .x = p.work.left + @divTrunc(p.work.right - p.work.left, 2),
            .y = p.work.top + @divTrunc(p.work.bottom - p.work.top, 2),
        };
    }

    fn fit(p: OwnedPlacement, width: i32, height: i32) w.RECT {
        const ww = @min(width, p.work.right - p.work.left);
        const hh = @min(height, p.work.bottom - p.work.top);
        const x = std.math.clamp(
            p.owner.left + @divFloor(p.owner.right - p.owner.left - ww, 2),
            p.work.left,
            p.work.right - ww,
        );
        const y = std.math.clamp(
            p.owner.top + @divFloor(p.owner.bottom - p.owner.top - hh, 2),
            p.work.top,
            p.work.bottom - hh,
        );
        return .{ .left = x, .top = y, .right = x + ww, .bottom = y + hh };
    }
};

/// Sizes the hidden HWND for the target DPI and applies the optional owner-relative placement.
pub fn apply(
    hwnd: w.HWND,
    style: u32,
    custom_caption: bool,
    size: Size,
    placement: ?OwnedPlacement,
) void {
    const dpi = w.GetDpiForWindow(hwnd);
    const scale = @as(f32, @floatFromInt(dpi)) / 96;
    var r: w.RECT = .{
        .left = 0,
        .top = 0,
        .right = @intFromFloat(@round(size.w * scale)),
        .bottom = @intFromFloat(@round(size.h * scale)),
    };
    if (custom_caption) {
        // The just-created window still has the unmodified native frame.
        // Measure it: AdjustWindowRectExForDpi can round differently than USER32.
        var outer: w.RECT = undefined;
        var client: w.RECT = undefined;
        var origin: w.POINT = .{ .x = 0, .y = 0 };
        if (w.GetWindowRect(hwnd, &outer) != 0 and w.GetClientRect(hwnd, &client) != 0 and
            w.ClientToScreen(hwnd, &origin) != 0)
        {
            r.left = outer.left - origin.x;
            r.right += outer.right - origin.x - client.right;
            r.bottom += outer.bottom - origin.y - client.bottom;
        } else {
            _ = w.AdjustWindowRectExForDpi(&r, style, 0, 0, dpi);
            r.top = 0;
        }
    } else {
        _ = w.AdjustWindowRectExForDpi(&r, style, 0, 0, dpi);
    }
    const flags = w.SWP_NOZORDER | w.SWP_NOACTIVATE | w.SWP_FRAMECHANGED;
    const width = r.right - r.left;
    const height = r.bottom - r.top;
    if (placement) |p| {
        const bounds = p.fit(width, height);
        _ = w.SetWindowPos(
            hwnd,
            null,
            bounds.left,
            bounds.top,
            bounds.right - bounds.left,
            bounds.bottom - bounds.top,
            flags,
        );
    } else {
        _ = w.SetWindowPos(hwnd, null, 0, 0, width, height, flags | w.SWP_NOMOVE);
    }
}
