const std = @import("std");
const testing = std.testing;
const core = @import("document.zig");
const Document = core.Document;
const position = @import("position.zig");
const formula = @import("inline_formula.zig");

const identity = core.Identity{ .id = 7, .generation = 1 };
const original = "前 $x$ 后";
const selected = core.Selection{ .anchor = "前 $x$".len, .caret = "前 ".len };

fn caret(at: usize) core.Selection {
    return .{ .anchor = at, .caret = at };
}

fn expectState(d: *const Document, text: []const u8, selection: core.Selection, rev: u64) !void {
    try testing.expectEqualStrings(text, d.text());
    try testing.expectEqual(selection, d.target().selection);
    try testing.expectEqual(rev, d.target().revision);
}

test "inline formula and following typing are separate, reversible transactions" {
    var d = try Document.init(testing.allocator, identity, original);
    defer d.deinit();
    try d.select(selected);
    try expectState(&d, original, selected, 0);
    const captured = d.target();
    const formula_end = caret("前 $E=mc^2$".len);
    const typed_end = caret("前 $E=mc^2$!".len);
    const edited = "前 $E=mc^2$ 后";
    const typed = "前 $E=mc^2$! 后";
    try testing.expectEqual(formula_end, (try d.replaceInlineFormula(captured, " E=mc^2 ")).?);
    try expectState(&d, edited, formula_end, 1);
    try testing.expectEqual(typed_end, (try d.typeText(d.target(), "!")).?);
    try expectState(&d, typed, typed_end, 2);
    try d.select(caret(0));
    try testing.expectEqual(formula_end, d.undo().?);
    try expectState(&d, edited, formula_end, 3);
    try testing.expectEqual(selected, d.undo().?);
    try testing.expect(d.undo() == null);
    try expectState(&d, original, selected, 4);
    // Undo restored identical source and selection, but not the old revision.
    try testing.expectError(error.StaleTarget, d.replaceInlineFormula(captured, "stale"));
    try testing.expectEqual(formula_end, d.redo().?);
    try expectState(&d, edited, formula_end, 5);
    try testing.expectEqual(typed_end, d.redo().?);
    try testing.expect(d.redo() == null);
    try expectState(&d, typed, typed_end, 6);
}

test "a captured selection cannot commit in another tab, generation or direction" {
    var d = try Document.init(testing.allocator, identity, original);
    defer d.deinit();
    try d.select(selected);
    const captured = d.target();
    for ([_]core.Identity{ .{ .id = 8, .generation = 1 }, .{ .id = 7, .generation = 2 } }) |id| {
        var other = try Document.init(testing.allocator, id, original);
        defer other.deinit();
        try other.select(selected);
        try testing.expectError(error.StaleTarget, other.replaceInlineFormula(captured, "y"));
        try expectState(&other, original, selected, 0);
        try testing.expect(other.undo() == null);
    }
    const forward = core.Selection{ .anchor = selected.caret, .caret = selected.anchor };
    try d.select(forward);
    try testing.expectError(error.StaleTarget, d.replaceInlineFormula(captured, "y"));
    try testing.expectError(error.StaleTarget, d.typeText(captured, "!"));
    try expectState(&d, original, forward, 0);
    try testing.expect(d.undo() == null);
}

test "unchanged edits keep redo; a successful new edit replaces the redo branch" {
    var d = try Document.init(testing.allocator, identity, original);
    defer d.deinit();
    try d.select(selected);
    _ = try d.typeText(d.target(), "first");
    _ = d.undo().?;
    try testing.expect(try d.replaceInlineFormula(d.target(), " \n ") == null);
    try testing.expect(try d.replaceInlineFormula(d.target(), "x") == null);
    try testing.expect(try d.typeText(d.target(), "$x$") == null);
    try expectState(&d, original, selected, 2);
    _ = d.redo().?;
    try expectState(&d, "前 first 后", caret("前 first".len), 3);
    _ = d.undo().?;
    _ = try d.replaceInlineFormula(d.target(), "\t a\n+ b \r\n");
    try testing.expect(d.redo() == null);
    try expectState(&d, "前 $a + b$ 后", caret("前 $a + b$".len), 5);
    _ = d.undo().?;
    try expectState(&d, original, selected, 6);
}

test "UTF-8 and CRLF are indivisible for movement, selection and inline plans" {
    const source = "甲\r\n乙";
    var d = try Document.init(testing.allocator, identity, source);
    defer d.deinit();
    const offsets = [_]usize{ 0, 3, 5, 8 };
    for (offsets[0..3], offsets[1..]) |a, b| {
        try testing.expectEqual(b, position.next(source, a));
        try testing.expectEqual(a, position.previous(source, b));
    }
    try testing.expectEqual(0, position.previous(source, 0));
    try testing.expectEqual(source.len, position.next(source, source.len));
    const selection = core.Selection{ .anchor = 3, .caret = 8 };
    try d.select(selection);
    for ([_]usize{ 1, 2, 4, 6, 7, 9, std.math.maxInt(usize) }) |bad| {
        try testing.expectError(error.InvalidRange, d.select(.{ .anchor = bad, .caret = 0 }));
        try testing.expectError(error.InvalidRange, d.select(.{ .anchor = 0, .caret = bad }));
        try testing.expect(try formula.plan(testing.allocator, source, 0, bad, "x") == null);
    }
    try testing.expect(try formula.plan(testing.allocator, source, 5, 3, "x") == null);
    try testing.expectError(error.InvalidUtf8, Document.init(testing.allocator, identity, "\x80"));
    try testing.expectError(error.InvalidUtf8, d.typeText(d.target(), "\xe4\xb8"));
    try testing.expectError(error.InvalidUtf8, d.replaceInlineFormula(d.target(), "\xff"));
    try expectState(&d, source, selection, 0);
    try testing.expect(d.undo() == null);
    _ = try d.typeText(d.target(), "中文");
    try expectState(&d, "甲中文", caret("甲中文".len), 1);
    _ = d.undo().?;
    try expectState(&d, source, selection, 2);
    _ = d.redo().?;
    try expectState(&d, "甲中文", caret("甲中文".len), 3);
}

test "deletion or typing cannot leave the caret between newly adjacent CR and LF" {
    var d = try Document.init(testing.allocator, identity, "\rx\n");
    defer d.deinit();
    const selection = core.Selection{ .anchor = 2, .caret = 1 };
    try d.select(selection);
    try testing.expectError(error.InvalidRange, d.typeText(d.target(), ""));
    try testing.expectError(error.InvalidRange, d.typeText(d.target(), "y\r"));
    try expectState(&d, "\rx\n", selection, 0);
    try testing.expect(d.undo() == null);
}

test "owned source survives borrowed insertion and consecutive deletions" {
    var bytes = [_]u8{ 'a', 'b' };
    var d = try Document.init(testing.allocator, identity, &bytes);
    defer d.deinit();
    bytes[0] = 'z';
    try d.select(caret(2));
    _ = try d.typeText(d.target(), d.text());
    try expectState(&d, "abab", caret(4), 1);
    try d.select(.{ .anchor = 4, .caret = 2 });
    _ = try d.typeText(d.target(), "");
    try d.select(.{ .anchor = 0, .caret = 2 });
    _ = try d.typeText(d.target(), "");
    try expectState(&d, "", caret(0), 3);
    _ = d.undo().?;
    try expectState(&d, "ab", .{ .anchor = 0, .caret = 2 }, 4);
    _ = d.undo().?;
    try expectState(&d, "abab", .{ .anchor = 4, .caret = 2 }, 5);
}

test "document limit includes the surrounding source and formula delimiters" {
    const bytes = try testing.allocator.alloc(u8, Document.max_text_bytes + 1);
    defer testing.allocator.free(bytes);
    @memset(bytes, 'a');
    try testing.expectError(error.DocumentTooLarge, Document.init(testing.allocator, identity, bytes));
    const full = bytes[0..Document.max_text_bytes];
    var d = try Document.init(testing.allocator, identity, full);
    defer d.deinit();
    const selection = core.Selection{ .anchor = 0, .caret = 2 };
    try d.select(selection);
    try testing.expectError(error.DocumentTooLarge, d.typeText(d.target(), "abc"));
    try testing.expectError(error.DocumentTooLarge, d.replaceInlineFormula(d.target(), "a"));
    try expectState(&d, full, selection, 0);
    try testing.expect(d.undo() == null);
    _ = try d.typeText(d.target(), "bc");
    _ = d.undo().?;
    try expectState(&d, full, selection, 2);
}

test "bounded history evicts the oldest change without shifting later undo positions" {
    var d = try Document.init(testing.allocator, identity, "");
    defer d.deinit();
    _ = try d.typeText(d.target(), "甲");
    for (0..128) |_| _ = try d.typeText(d.target(), "!");
    for (0..128) |_| _ = d.undo().?;
    try testing.expect(d.undo() == null);
    try expectState(&d, "甲", caret("甲".len), 257);
    _ = d.redo().?;
    try expectState(&d, "甲!", caret("甲!".len), 258);
}

fn failureScenario(allocator: std.mem.Allocator) !void {
    var d = try Document.init(allocator, identity, original);
    defer d.deinit();
    try d.select(selected);
    _ = d.typeText(d.target(), "old") catch |err| {
        try expectState(&d, original, selected, 0);
        try testing.expect(d.undo() == null and d.redo() == null);
        return err;
    };
    _ = d.undo().?;
    _ = d.replaceInlineFormula(d.target(), "E=mc^2") catch |err| {
        try expectState(&d, original, selected, 2);
        try testing.expect(d.undo() == null);
        _ = d.redo().?;
        try expectState(&d, "前 old 后", caret("前 old".len), 3);
        return err;
    };
    const edited = "前 $E=mc^2$ 后";
    const end = caret("前 $E=mc^2$".len);
    try expectState(&d, edited, end, 3);
    try testing.expect(d.redo() == null);
    _ = d.typeText(d.target(), "!") catch |err| {
        try expectState(&d, edited, end, 3);
        _ = d.undo().?;
        try expectState(&d, original, selected, 4);
        _ = d.redo().?;
        try expectState(&d, edited, end, 5);
        return err;
    };
    try expectState(&d, "前 $E=mc^2$! 后", caret("前 $E=mc^2$!".len), 4);
}

test "every allocation failure preserves bytes, selection, revision and usable history" {
    try testing.checkAllAllocationFailures(testing.allocator, failureScenario, .{});
}
