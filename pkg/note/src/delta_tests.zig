const std = @import("std");
const note = @import("root.zig");

test "input snapshots produce one undoable UTF-8 and CRLF transaction" {
    const old = "甲\r\n丙";
    const now = "乙\n丙";
    const change = note.delta(old, now, .{ .anchor = 2, .caret = 4 }).?;
    try std.testing.expectEqual(note.Range{ .start = 0, .end = "甲\r\n".len }, change.range);
    try std.testing.expectEqualStrings("乙\n", change.text);
    try std.testing.expectEqual(note.Selection{ .anchor = 0, .caret = 4 }, change.selection);
    var doc = try note.Document.init(std.testing.allocator, .{ .id = 1, .generation = 1 }, old);
    defer doc.deinit();
    _ = (try doc.replace(doc.target(), change.range, change.text, change.selection)).?;
    try std.testing.expectEqualStrings(now, doc.text());
    _ = doc.undo().?;
    try std.testing.expectEqualStrings(old, doc.text());
    _ = doc.redo().?;
    try std.testing.expectEqualStrings(now, doc.text());
}
