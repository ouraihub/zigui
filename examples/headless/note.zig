//! Public consumer: verify the same edit sequence without an editor or a file.
const std = @import("std");
const t = std.testing;
const note = @import("zigui_note");
const id = note.Identity{ .id = 19, .generation = 1 };

fn caret(at: usize) note.Selection {
    return .{ .anchor = at, .caret = at };
}

fn expect(doc: *const note.Document, source: []const u8, selection: note.Selection, revision: u64) !void {
    try t.expectEqualStrings(source, doc.text());
    try t.expectEqual(note.Target{ .identity = id, .selection = selection, .revision = revision }, doc.target());
}

fn apply(doc: *note.Document, target: note.Target, edit: note.markdown.paragraph_actions.Edit) !void {
    _ = try doc.replace(target, .{ .start = edit.from, .end = edit.to }, edit.text, .{ .anchor = edit.start, .caret = edit.end });
}

test "a delayed table edit cannot overwrite committed Chinese text or its undo" {
    const source = "前\r\n| A |\r\n| -: |\r\n| 甲 |\r\n后\r\n";
    const start = std.mem.indexOf(u8, source, "甲").?;
    const reverse = note.Selection{ .anchor = start + "甲".len, .caret = start };
    var doc = try note.Document.init(t.allocator, id, source);
    defer doc.deinit();
    try doc.select(reverse);
    const captured = doc.target();
    const table = note.markdown.table_actions.locate(doc.text(), start).?;
    const edit = (try table.plan(t.allocator, .row_above)).?;
    defer t.allocator.free(edit.text);
    _ = try doc.typeText(captured, "乙丙");
    try t.expectError(error.StaleTarget, apply(&doc, captured, edit));
    try expect(&doc, "前\r\n| A |\r\n| -: |\r\n| 乙丙 |\r\n后\r\n", caret(start + "乙丙".len), 1);
    _ = doc.undo().?;
    try t.expectError(error.StaleTarget, apply(&doc, captured, edit));
    try expect(&doc, source, reverse, 2);
    const fresh = note.markdown.table_actions.locate(doc.text(), start).?;
    const insert = (try fresh.plan(t.allocator, .row_above)).?;
    defer t.allocator.free(insert.text);
    try apply(&doc, doc.target(), insert);
    const expanded = "前\r\n| A |\r\n| -: |\r\n|  |\r\n| 甲 |\r\n后\r\n";
    try expect(&doc, expanded, caret(start), 3);
    try t.expect(doc.redo() == null);
    _ = doc.undo().?;
    try expect(&doc, source, reverse, 4);
    _ = doc.redo().?;
    try expect(&doc, expanded, caret(start), 5);
}

test "a multiline formula block is one undoable edit; invalid input keeps redo" {
    const source = "前\r\n后";
    var doc = try note.Document.init(t.allocator, id, source);
    defer doc.deinit();
    const before = caret("前".len);
    try doc.select(before);
    const target = doc.target();
    const edit = (try note.formula_block.build(t.allocator, doc.text(), before.anchor, before.caret, true, "a\r\n+b")).?;
    defer t.allocator.free(edit.text);
    try apply(&doc, target, edit);
    const prefix = "前\r\n\r\n$$\r\na\r\n+b\r\n$$\r\n";
    const changed = prefix ++ "\r\n后";
    try expect(&doc, changed, caret(prefix.len), 1);
    _ = doc.undo().?;
    try t.expectError(error.InvalidUtf8, doc.replaceInlineFormula(doc.target(), "\xff"));
    try t.expectError(error.InvalidRange, doc.select(caret(1)));
    try t.expectError(error.InvalidRange, doc.select(caret("前\r".len)));
    try t.expect(try doc.replaceInlineFormula(doc.target(), "  \n") == null);
    try expect(&doc, source, before, 2);
    _ = doc.redo().?;
    try expect(&doc, changed, caret(prefix.len), 3);
}

test "reopening identical bytes rejects previous generation even at the same selection" {
    const bytes = "示例\r\n结尾\n";
    var original = try note.Document.init(t.allocator, id, bytes);
    defer original.deinit();
    var reopened = try note.Document.init(t.allocator, .{ .id = id.id, .generation = 2 }, bytes);
    defer reopened.deinit();
    const selection = note.Selection{ .anchor = bytes.len, .caret = "示".len };
    try original.select(selection);
    try reopened.select(selection);
    const current = reopened.target();
    try t.expectError(error.StaleTarget, reopened.typeText(original.target(), "替换"));
    try t.expectEqualStrings(bytes, reopened.text());
    try t.expectEqual(current, reopened.target());
    try t.expect(reopened.undo() == null);
    _ = try reopened.replaceInlineFormula(current, "x^2");
    try t.expectEqualStrings("示$x^2$", reopened.text());
    try t.expectEqual(selection, reopened.undo().?);
    try t.expectEqualStrings(bytes, reopened.text());
}
