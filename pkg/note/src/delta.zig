//! Derive one transaction from a committed input snapshot.
const pos = @import("position.zig");
const Selection = @import("document.zig").Selection;

pub const Delta = struct { range: pos.Range, text: []const u8, selection: Selection };

/// Shrink the proposed edit without cutting UTF-8 or a CRLF on either side.
pub fn delta(old: []const u8, now: []const u8, selection: Selection) ?Delta {
    var left: usize = 0;
    const common = @min(old.len, now.len);
    while (left < common and old[left] == now[left]) left += 1;
    if (left == old.len and left == now.len) return null;
    while (!pos.isBoundary(old, left) or !pos.isBoundary(now, left)) left -= 1;
    var tail: usize = 0;
    while (tail < common - left and old[old.len - tail - 1] == now[now.len - tail - 1]) tail += 1;
    while (!pos.isBoundary(old, old.len - tail) or !pos.isBoundary(now, now.len - tail)) tail -= 1;
    return .{
        .range = .{ .start = left, .end = old.len - tail },
        .text = now[left .. now.len - tail],
        .selection = .{ .caret = pos.floor(now, selection.caret), .anchor = pos.floor(now, selection.anchor) },
    };
}
