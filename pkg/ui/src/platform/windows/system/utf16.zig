//! UTF-8 to UTF-16 for DirectWrite, with the byte offset of every UTF-16 unit: DirectWrite
//! counts in UTF-16 units, zigui in bytes. Bad bytes become U+FFFD, one unit for one byte.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Utf16 = struct {
    units: []u16,
    /// `bytes[i]` is the UTF-8 offset where unit `i`'s codepoint starts; one entry more than
    /// `units`, holding the string's length.
    bytes: []u32,

    pub fn byteAt(u: Utf16, unit: usize) u32 {
        return u.bytes[@min(unit, u.bytes.len - 1)];
    }
};

pub fn convert(arena: Allocator, str: []const u8) Allocator.Error!Utf16 {
    const units = try arena.alloc(u16, str.len * 2);
    const bytes = try arena.alloc(u32, str.len * 2 + 1);
    var n: usize = 0;
    var i: usize = 0;
    while (i < str.len) {
        const start: u32 = @intCast(i);
        var cp: u21 = std.unicode.replacement_character;
        var len: usize = 1;
        if (std.unicode.utf8ByteSequenceLength(str[i])) |l| {
            if (i + l <= str.len) {
                if (std.unicode.utf8Decode(str[i..][0..l])) |v| {
                    cp = v;
                    len = l;
                } else |_| {}
            }
        } else |_| {}
        i += len;
        if (cp >= 0x10000) {
            const v = cp - 0x10000;
            units[n] = @intCast(0xD800 + (v >> 10));
            units[n + 1] = @intCast(0xDC00 + (v & 0x3FF));
            bytes[n] = start;
            bytes[n + 1] = start;
            n += 2;
        } else {
            units[n] = @intCast(cp);
            bytes[n] = start;
            n += 1;
        }
    }
    bytes[n] = @intCast(str.len);
    return .{ .units = units[0..n], .bytes = bytes[0 .. n + 1] };
}

test "every unit maps back to the byte its codepoint starts at" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // a (1 byte), 中 (3 bytes), 😀 (4 bytes, two units), a bad byte.
    const u = try convert(arena.allocator(), "a中😀\xff");
    try std.testing.expectEqualSlices(u16, &.{ 'a', 0x4E2D, 0xD83D, 0xDE00, 0xFFFD }, u.units);
    try std.testing.expectEqualSlices(u32, &.{ 0, 1, 4, 4, 8, 9 }, u.bytes);
    try std.testing.expectEqual(@as(u32, 9), u.byteAt(99));
}
