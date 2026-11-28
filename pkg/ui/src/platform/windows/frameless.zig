//! Where a point in a frameless window is, for WM_NCHITTEST: a resize border, the caption
//! the view declared, or the client area. Interactive boxes over the caption (its buttons)
//! stay client, so they get the click. Pure: logical points in, a hit code out.
const std = @import("std");
const w = @import("win32.zig");
const types = @import("../../types.zig");
const intent = @import("../../intent.zig");
const context = @import("../../context.zig");

/// Logical points of the invisible resize border inside the window's edge.
pub const border: f32 = 6;

pub fn hitTest(
    p: types.Point,
    size: types.Size,
    maximized: bool,
    regions: []const intent.RegionRect,
    hits: []const context.Hit,
) isize {
    if (!maximized) {
        const left = p.x < border;
        const right = p.x >= size.w - border;
        const top = p.y < border;
        const bottom = p.y >= size.h - border;
        if (top and left) return w.HTTOPLEFT;
        if (top and right) return w.HTTOPRIGHT;
        if (bottom and left) return w.HTBOTTOMLEFT;
        if (bottom and right) return w.HTBOTTOMRIGHT;
        if (left) return w.HTLEFT;
        if (right) return w.HTRIGHT;
        if (top) return w.HTTOP;
        if (bottom) return w.HTBOTTOM;
    }
    for (hits) |h| if (h.rect.contains(p)) {
        // A widget on the title bar, not the bar itself (the bar is no widget).
        return w.HTCLIENT;
    };
    for (regions) |r| if (r.rect.contains(p)) return switch (r.kind) {
        .caption => w.HTCAPTION,
    };
    return w.HTCLIENT;
}

const testing = std.testing;

test "borders resize, the caption drags, buttons on it stay clickable" {
    const at = struct {
        const size: types.Size = .{ .w = 400, .h = 300 };
        const regions = [_]intent.RegionRect{.{
            .rect = .{ .w = 400, .h = 32 },
            .kind = .caption,
        }};
        const hits = [_]context.Hit{.{
            .id = 1,
            .rect = .{ .x = 354, .w = 46, .h = 32 },
            .parent = context.none,
            .focusable = false,
            .cursor = .arrow,
        }};
        fn f(x: f32, y: f32, max: bool) isize {
            return hitTest(.{ .x = x, .y = y }, size, max, &regions, &hits);
        }
    }.f;
    try testing.expectEqual(@as(isize, w.HTTOPLEFT), at(2, 2, false));
    try testing.expectEqual(@as(isize, w.HTBOTTOM), at(200, 298, false));
    try testing.expectEqual(@as(isize, w.HTCAPTION), at(100, 16, false));
    try testing.expectEqual(@as(isize, w.HTCLIENT), at(370, 16, false));
    try testing.expectEqual(@as(isize, w.HTCLIENT), at(100, 100, false));
    // Maximized windows have no resize border: the top edge is caption.
    try testing.expectEqual(@as(isize, w.HTCAPTION), at(100, 2, true));
}
