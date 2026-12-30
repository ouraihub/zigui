//! Prepare a single-line Markdown formula replacement.
const std = @import("std");
const mem = std.mem;
const position = @import("position.zig");

pub const Edit = struct { from: usize, to: usize, text: []const u8, start: usize, end: usize };

/// Null for an empty formula or invalid range. The caller frees the returned text.
pub fn plan(allocator: mem.Allocator, source: []const u8, start: usize, end: usize, input: []const u8) std.mem.Allocator.Error!?Edit {
    const range = position.Range{ .start = start, .end = end };
    if (!range.valid(source)) return null;
    // Markdown requires non-whitespace immediately inside both dollar signs.
    const latex = mem.trim(u8, input, &std.ascii.whitespace);
    if (latex.len == 0) return null;
    const result = try allocator.alloc(u8, latex.len + 2);
    result[0] = '$';
    for (latex, result[1..][0..latex.len]) |ch, *out| {
        out.* = if (ch == '\r' or ch == '\n') ' ' else ch;
    }
    result[result.len - 1] = '$';
    const caret = start + result.len;
    return .{ .from = start, .to = end, .text = result, .start = caret, .end = caret };
}

test "inline formula commit replaces only the selected source and stays on one line" {
    const allocator = std.testing.allocator;
    const source = "前 ab 后";
    try std.testing.expect(try plan(allocator, source, 0, 0, " \t\r\n") == null);
    const edit = (try plan(allocator, source, "前 ".len, "前 ab".len, " \tx\n+ y\r\n")).?;
    defer allocator.free(edit.text);
    const result = try mem.concat(allocator, u8, &.{ source[0..edit.from], edit.text, source[edit.to..] });
    defer allocator.free(result);
    try std.testing.expectEqualStrings("前 $x + y$ 后", result);
    try std.testing.expectEqual("前 $x + y$".len, edit.start);
}
