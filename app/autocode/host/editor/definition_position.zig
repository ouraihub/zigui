//! Coordinates in the exact UTF-8 snapshot sent to or read for the language server.
const std = @import("std");

pub const Line = struct { offset: usize, text: []const u8 };

pub const Lines = struct {
    remaining: ?[]const u8,
    offset: usize = 0,

    pub fn next(self: *Lines) ?Line {
        const bytes = self.remaining orelse return null;
        const end = std.mem.indexOfAny(u8, bytes, "\r\n") orelse bytes.len;
        const current: Line = .{ .offset = self.offset, .text = bytes[0..end] };
        if (end == bytes.len) {
            self.remaining = null;
        } else {
            const next_line = end + @as(usize, if (bytes[end] == '\r' and end + 1 < bytes.len and bytes[end + 1] == '\n') 2 else 1);
            self.remaining = bytes[next_line..];
            self.offset += next_line;
        }
        return current;
    }
};

pub fn lineAt(text: []const u8, index: u32) ?Line {
    var rows: Lines = .{ .remaining = text };
    var row: u32 = 0;
    while (rows.next()) |line| : (row += 1) {
        if (row == index) return line;
    }
    return null;
}

pub fn byteAt(line: []const u8, column: u32) ?usize {
    var left = column;
    var i: usize = 0;
    while (left > 0 and i < line.len) {
        const len = std.unicode.utf8ByteSequenceLength(line[i]) catch return null;
        if (len > line.len - i) return null;
        const scalar = std.unicode.utf8Decode(line[i..][0..len]) catch return null;
        const units: u32 = if (scalar > 0xffff) 2 else 1;
        if (left < units) return null;
        left -= units;
        i += len;
    }
    return if (left == 0) i else null;
}

test "UTF-16 navigation rejects surrogate halves and respects LSP line endings" {
    const t = std.testing;
    const text = "first\r\n😀é\r\nlast\r";
    const row = lineAt(text, 1).?;
    try t.expectEqual(@as(usize, 7), row.offset);
    try t.expectEqual(@as(?usize, 4), byteAt(row.text, 2));
    try t.expectEqual(@as(?usize, 6), byteAt(row.text, 3));
    try t.expectEqual(null, byteAt(row.text, 1));
    try t.expectEqual(null, byteAt(row.text, 4));
    try t.expectEqualStrings("", lineAt(text, 3).?.text);
    try t.expectEqual(null, lineAt(text, 4));
}
