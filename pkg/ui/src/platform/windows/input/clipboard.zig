//! The system clipboard as `intent.Clipboard`: CF_UNICODETEXT, `\n` here and `\r\n` there.
//! Opening fails while another program holds the clipboard; that reads as "no text" and a
//! failed write, never an error the view must handle.
const std = @import("std");
const Allocator = std.mem.Allocator;
const w = @import("../system/win32.zig");
const intent = @import("../../../core/intent.zig");
const utf16 = @import("../system/utf16.zig");

pub const SystemClipboard = struct {
    gpa: Allocator,
    owner: ?w.HWND,

    pub fn clipboard(s: *SystemClipboard) intent.Clipboard {
        return .{ .ptr = s, .vtable = &.{ .read = read, .write = write } };
    }

    fn read(p: *anyopaque, arena: Allocator) ?[]const u8 {
        const s: *SystemClipboard = @ptrCast(@alignCast(p));
        if (w.OpenClipboard(s.owner) == 0) return null;
        defer _ = w.CloseClipboard();
        const h = w.GetClipboardData(w.CF_UNICODETEXT) orelse return null;
        const count = w.GlobalSize(h) / @sizeOf(u16);
        if (count == 0) return null;
        const ptr: [*]const u16 = @ptrCast(@alignCast(w.GlobalLock(h) orelse return null));
        defer _ = w.GlobalUnlock(h);
        const units = ptr[0..count];
        const end = std.mem.indexOfScalar(u16, units, 0) orelse return null;
        return fromWide(arena, units[0..end]) catch null;
    }

    fn write(p: *anyopaque, str: []const u8) bool {
        const s: *SystemClipboard = @ptrCast(@alignCast(p));
        if (std.mem.indexOfScalar(u8, str, 0) != null) return false;
        var arena = std.heap.ArenaAllocator.init(s.gpa);
        defer arena.deinit();
        const u = utf16.convert(arena.allocator(), str) catch return false;
        defer std.crypto.secureZero(u16, u.units);
        const units = wideLen(u.units);
        const h = w.GlobalAlloc(w.GMEM_MOVEABLE, units * @sizeOf(u16)) orelse return false;
        var transferred = false;
        defer if (!transferred) {
            if (w.GlobalLock(h)) |storage| {
                const bytes: [*]u16 = @ptrCast(@alignCast(storage));
                std.crypto.secureZero(u16, bytes[0..units]);
                _ = w.GlobalUnlock(h);
            }
            _ = w.GlobalFree(h);
        };
        const dst: [*]u16 = @ptrCast(@alignCast(w.GlobalLock(h) orelse return false));
        toWide(u.units, dst[0..units]);
        _ = w.GlobalUnlock(h);
        if (w.OpenClipboard(s.owner) == 0) return false;
        defer _ = w.CloseClipboard();
        if (w.EmptyClipboard() == 0) return false;
        transferred = w.SetClipboardData(w.CF_UNICODETEXT, h) != null;
        return transferred;
    }
};

/// UTF-16 with `\r\n` to UTF-8 with `\n`; unpaired surrogates become U+FFFD.
pub fn fromWide(arena: Allocator, units: []const u16) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(arena);
    var i: usize = 0;
    while (i < units.len) : (i += 1) {
        var cp: u21 = units[i];
        if (cp == '\r' and i + 1 < units.len and units[i + 1] == '\n') continue;
        const next: u21 = if (i + 1 < units.len) units[i + 1] else 0;
        if (cp >= 0xD800 and cp <= 0xDBFF and next >= 0xDC00 and next <= 0xDFFF) {
            cp = 0x10000 + ((cp - 0xD800) << 10) + (next - 0xDC00);
            i += 1;
        } else if (cp >= 0xD800 and cp <= 0xDFFF) cp = 0xFFFD;
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &buf) catch unreachable; // never a surrogate
        try out.appendSlice(arena, buf[0..n]);
    }
    return out.toOwnedSlice(arena);
}

/// Units `toWide` writes for `units`, the NUL included.
fn wideLen(units: []const u16) usize {
    var n: usize = 1;
    for (units) |c| n += if (c == '\n') 2 else 1;
    return n;
}

/// UTF-16 with `\n` to NUL-terminated UTF-16 with `\r\n`, `wideLen(units)` long.
fn toWide(units: []const u16, dst: []u16) void {
    var n: usize = 0;
    for (units) |c| {
        if (c == '\n') {
            dst[n] = '\r';
            n += 1;
        }
        dst[n] = c;
        n += 1;
    }
    dst[n] = 0;
}

test "wide text converts both ways, line breaks and surrogate pairs included" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const str = "a\n中😀";
    const u = try utf16.convert(a, str);
    const buf = try a.alloc(u16, wideLen(u.units));
    toWide(u.units, buf);
    const wide = buf[0 .. buf.len - 1];
    try std.testing.expectEqualSlices(u16, &.{ 'a', '\r', '\n', 0x4E2D, 0xD83D, 0xDE00 }, wide);
    try std.testing.expectEqualStrings(str, try fromWide(a, wide));
    try std.testing.expectEqualStrings("\u{FFFD}", try fromWide(a, &.{0xD800}));
}
