//! Hit testing inside the client area of a window with a custom caption. The native
//! frame handles the other edges. Interactive caption widgets stay clickable.
const std = @import("std");
const w = @import("../system/win32.zig");
const types = @import("../../../core/types.zig");
const intent = @import("../../../core/intent.zig");
const context = @import("../../../frame/context.zig");

pub fn hitTest(
    p: types.Point,
    top_resize: f32,
    regions: []const intent.RegionRect,
    hits: []const context.Hit,
) isize {
    if (p.y >= 0 and p.y < top_resize) return w.HTTOP;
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

test "top edge resizes, the caption drags, buttons on it stay clickable" {
    const at = struct {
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
            return hitTest(.{ .x = x, .y = y }, if (max) 0 else 6, &regions, &hits);
        }
    }.f;
    try testing.expectEqual(@as(isize, w.HTTOP), at(200, 2, false));
    try testing.expectEqual(@as(isize, w.HTCLIENT), at(200, 298, false));
    try testing.expectEqual(@as(isize, w.HTCAPTION), at(100, 16, false));
    try testing.expectEqual(@as(isize, w.HTCLIENT), at(370, 16, false));
    try testing.expectEqual(@as(isize, w.HTCLIENT), at(100, 100, false));
    // Maximized windows have no resize border: the top edge is caption.
    try testing.expectEqual(@as(isize, w.HTCAPTION), at(100, 2, true));
}
