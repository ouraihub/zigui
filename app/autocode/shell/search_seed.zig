//! Capture only a bounded same-line query; the picker owns its own EditBuffer.
const std = @import("std");
const Seed = @import("autocode_project_contract").SearchSeed;
const Range = @import("zigui_ui").EditRange;

pub fn capture(seed: *Seed, text: []const u8, selection: Range) void {
    seed.len = 0;
    var start = @min(selection.start, selection.end);
    var end = @max(selection.start, selection.end);
    if (end > text.len) return;
    seed.selected = start != end;
    if (seed.selected) {
        if (end - start > seed.bytes.len or std.mem.indexOfAny(u8, text[start..end], "\r\n") != null) return;
    } else {
        if (start == text.len or !wordByte(text[start])) {
            if (start == 0 or !wordByte(text[start - 1])) return;
        }
        while (start != 0 and wordByte(text[start - 1])) : (start -= 1) {
            if (end - start == seed.bytes.len) return;
        }
        while (end != text.len and wordByte(text[end])) : (end += 1) {
            if (end - start == seed.bytes.len) return;
        }
    }
    @memcpy(seed.bytes[0 .. end - start], text[start..end]);
    seed.len = end - start;
}

fn wordByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_' or byte >= 0x80;
}

test "search seed keeps selected text and rejects partial oversized words" {
    var seed: Seed = .{};
    capture(&seed, "hello 开发!", .{ .start = 9, .end = 9 });
    try std.testing.expectEqualStrings("开发", seed.text());
    try std.testing.expect(!seed.selected);
    capture(&seed, "two words!", .{ .start = 9, .end = 0 });
    try std.testing.expectEqualStrings("two words", seed.text());
    try std.testing.expect(seed.selected);
    const long: [1024]u8 = @splat('x');
    capture(&seed, &long, .{ .start = 512, .end = 512 });
    try std.testing.expectEqualStrings("", seed.text());
}
