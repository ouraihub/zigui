const std = @import("std");
const mem = std.mem;
const planner = @import("paragraph_actions.zig");
const boundary = @import("../position.zig").isBoundary;
const Kind = planner.Kind;
const plan = planner.plan;
const enabled = planner.enabled;
const canEditLines = planner.canEditLines;
const tablePlan = planner.tablePlan;

fn expectEdit(doc: []const u8, start: usize, end: usize, kind: Kind, crlf: bool, expected: []const u8, selected: []const u8) !void {
    const a = std.testing.allocator;
    const edit = (try plan(a, doc, start, end, kind, crlf)) orelse return error.ExpectedEdit;
    defer a.free(edit.text);
    const actual = try mem.concat(a, u8, &.{ doc[0..edit.from], edit.text, doc[edit.to..] });
    defer a.free(actual);
    try std.testing.expectEqualStrings(expected, actual);
    try std.testing.expect(boundary(actual, edit.start) and boundary(actual, edit.end));
    try std.testing.expectEqualStrings(selected, actual[edit.start..edit.end]);
}

test "block shortcuts and UTF-8 line selections" {
    try expectEdit("- 甲乙\r\n7) next\r\nlast", 5, 19, .heading2, true, "## 甲乙\r\n## next\r\nlast", "乙\r\n## next\r\n");
    try expectEdit("text\r\n", 0, 6, .heading1, true, "# text\r\n", "text\r\n");
    try expectEdit("  + [X] 完成", 0, 0, .toggle_task, false, "  + [ ] 完成", "");
    try expectEdit("Sample", 0, 6, .formula, false, "Sample\n\n$$\n\n$$", "");
    try expectEdit("Sample", 0, 6, .rule, false, "---", "");
    try expectEdit("Sample", 0, 6, .task, false, "- [ ] Sample", "Sample");
    try expectEdit("- [ ] ", 6, 6, .fence, false, "```\n\n```", "");
    const tasks = "- [ ] 甲\r\n- [x] 乙";
    try expectEdit(tasks, 6, tasks.len, .fence, true, "```\r\n甲\r\n乙\r\n```", "甲\r\n乙");
    try expectEdit("a - [ ] b", 0, 0, .fence, false, "```\na - [ ] b\n```", "");
    try expectEdit("a\r\n甲\r\nb", 3, 6, .mermaid, true, "a\r\n\r\n```mermaid\r\n甲\r\n```\r\n\r\nb", "甲");
    try expectEdit("甲\n乙", 0, 7, .warning, false, "> [!WARNING]\n> 甲\n> 乙", "");
    try expectEdit("甲[^7]", 0, 3, .footnote, false, "甲[^7][^8]\n\n[^8]: ", "");
    try expectEdit("\xef\xbb\xbf甲", 0, 0, .front_matter, true, "\xef\xbb\xbf---\r\ntitle: \r\n---\r\n甲", "");
}

test "unchanged and fenced actions never allocate" {
    var storage: [0]u8 = .{};
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    const a = fixed.allocator();
    try std.testing.expect(try plan(a, "# Same", 3, 3, .heading1, false) == null);
    try std.testing.expect(try plan(a, "---\ntitle: taken\n---\nbody", 22, 22, .front_matter, false) == null);
    try std.testing.expect(try plan(a, "> [!NOTE]\n> Body", 3, 3, .note, false) == null);
    const doc = "before\r\n ````lang\r\n```\r\n甲\r\n ````` \r\nafter";
    const inside = mem.indexOf(u8, doc, "甲").?;
    try std.testing.expect(try plan(a, doc, inside, inside, .indent, true) == null);
    try std.testing.expect(!enabled(doc, 0, inside, .quote));
    try std.testing.expect(enabled(doc, 0, "before\r\n".len, .quote));
    try std.testing.expect(enabled(doc, doc.len, doc.len, .quote));
    try std.testing.expect(!canEditLines("- > ```\n  > code\n  > ```\nplain", 12, 12));
    try std.testing.expect(!canEditLines("```\n> ```\ncode\n```", 10, 10));
    try std.testing.expect(!canEditLines("```\n    ```\ncode\n```", 12, 12));
    try std.testing.expectError(error.InvalidRange, plan(a, "甲", 1, 3, .rule, false));
    try std.testing.expectError(error.InvalidRange, plan(a, "x\r\ny", 2, 2, .rule, true));
}

test "sized tables append without destroying text and put the caret in the first data row" {
    const a = std.testing.allocator;
    const edit = (try tablePlan(a, "Sample\r\nnext", 0, 6, true, 1, 2)).?;
    defer a.free(edit.text);
    try std.testing.expectEqual(@as(usize, 6), edit.from);
    try std.testing.expectEqual(edit.from, edit.to);
    try std.testing.expectEqualStrings("\r\n\r\n|  |\r\n| --- |\r\n|  |\r\n|  |\r\n", edit.text);
    try std.testing.expectEqualStrings(" |\r\n|  |\r\n", edit.text[edit.start - edit.from ..]);
    const header = (try tablePlan(a, "", 0, 0, false, 1, 0)).?;
    defer a.free(header.text);
    try std.testing.expectEqualStrings("|  |\n| --- |", header.text);
    try std.testing.expectEqual(@as(usize, 2), header.start);
    try std.testing.expectError(error.InvalidTableSize, tablePlan(a, "", 0, 0, false, 1, 20));
    try std.testing.expectError(error.InvalidTableSize, tablePlan(a, "", 0, 0, false, 21, 1));
}
