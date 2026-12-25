//! Keep client geometry and input scale in sync across Win32 DPI and frame changes.
const w = @import("../system/win32.zig");
const frameless = @import("frameless.zig");
const Translator = @import("../input/translate.zig").Translator;
const Context = @import("../../../frame/context.zig").Context;
const types = @import("../../../core/types.zig");

/// Use the same pixels-per-point factor for layout and input.
pub fn applyDpi(ctx: *Context, translator: *Translator, dpi: u32) void {
    const s: f32 = @as(f32, @floatFromInt(dpi)) / 96;
    ctx.scale = s;
    translator.scale = s;
}

/// Refresh the logical viewport after a client size change.
pub fn resized(hwnd: w.HWND, ctx: *Context) void {
    var rc: w.RECT = undefined;
    _ = w.GetClientRect(hwnd, &rc);
    ctx.size = .{
        .w = @as(f32, @floatFromInt(rc.right - rc.left)) / ctx.scale,
        .h = @as(f32, @floatFromInt(rc.bottom - rc.top)) / ctx.scale,
    };
}

/// Apply the suggested WM_DPICHANGED bounds after updating the scale.
pub fn moveToSuggested(hwnd: w.HWND, lp: w.LPARAM) void {
    const r: *const w.RECT = @ptrFromInt(@as(usize, @bitCast(lp)));
    const flags = w.SWP_NOZORDER | w.SWP_NOACTIVATE;
    const rw = r.right - r.left;
    const rh = r.bottom - r.top;
    _ = w.SetWindowPos(hwnd, null, r.left, r.top, rw, rh, flags);
}

/// Let Windows handle the native edges while the view owns the caption.
pub fn nonClient(
    hwnd: w.HWND,
    c: *const Context,
    msg: u32,
    wp: w.WPARAM,
    lp: w.LPARAM,
) ?w.LRESULT {
    switch (msg) {
        w.WM_NCCALCSIZE => {
            if (wp == 0) return null;
            // Match GPUI on Windows: let the OS size the frame, then extend only
            // the top of the client area for the custom title bar.
            const p: *w.NCCALCSIZE_PARAMS = @ptrFromInt(@as(usize, @bitCast(lp)));
            const top = p.rgrc[0].top;
            const result = w.DefWindowProcW(hwnd, msg, wp, lp);
            p.rgrc[0].top = top;
            if (w.IsZoomed(hwnd) != 0) p.rgrc[0].top += captionResizeHeight(hwnd);
            return result;
        },
        w.WM_NCHITTEST => {
            const native = w.DefWindowProcW(hwnd, msg, wp, lp);
            if (native != w.HTCLIENT) return native;
            var pt = w.pointOf(lp);
            _ = w.ScreenToClient(hwnd, &pt);
            const s = c.scale;
            const p: types.Point = .{
                .x = @as(f32, @floatFromInt(pt.x)) / s,
                .y = @as(f32, @floatFromInt(pt.y)) / s,
            };
            const top_resize: f32 = if (w.IsZoomed(hwnd) != 0)
                0
            else
                @as(f32, @floatFromInt(captionResizeHeight(hwnd))) / s;
            return frameless.hitTest(p, top_resize, c.regions.items, c.hits.items);
        },
        else => unreachable,
    }
}

fn captionResizeHeight(hwnd: w.HWND) i32 {
    const dpi = w.GetDpiForWindow(hwnd);
    return w.GetSystemMetricsForDpi(w.SM_CYFRAME, dpi) +
        w.GetSystemMetricsForDpi(w.SM_CXPADDEDBORDER, dpi);
}
