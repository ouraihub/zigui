//! Parser consumer tests: delimiters must not steal prose, prices or code.
const std = @import("std");
const md = @import("zigui_markdown");
const t = std.testing;

test "inline math isolates punctuation, escaped prices and literal code from note references" {
    const text = "费用 $5 到 $10，\\$20。 $x_1 * x_2$ `[^skip]` \\(y^2\\) [^来源] $open";
    var it = md.InlineIterator.init(text);
    try t.expectEqual(md.InlineKind.escape, it.next().?.kind);
    const eq = it.next().?;
    try t.expectEqual(md.InlineKind.math, eq.kind);
    try t.expectEqualStrings("x_1 * x_2", eq.text.slice(text));
    try t.expectEqual(md.InlineKind.code, it.next().?.kind);
    try t.expectEqualStrings("y^2", it.next().?.text.slice(text));
    const note = it.next().?;
    try t.expectEqual(md.InlineKind.footnote, note.kind);
    try t.expectEqualStrings("来源", note.text.slice(text));
    try t.expect(it.next() == null);
    const github = "$`x_1 * x_2`$ and `$price$`";
    var spans = md.InlineIterator.init(github);
    const wrapped = spans.next().?;
    try t.expect(wrapped.kind == .math);
    try t.expectEqualStrings("x_1 * x_2", wrapped.text.slice(github));
    try t.expect(spans.next().?.kind == .code);
    var cells = md.tables.Cells.init("| $|x|$ | $a\\mid b$ |");
    try t.expectEqualStrings("$|x|$", cells.next().?);
    try t.expectEqualStrings("$a\\mid b$", cells.next().?);
}

test "partial display and indented note continuation resume across every byte boundary" {
    const input = "let $x$[^1]\r\n> $$\r\n> x_a = a * b\r\n> $$\r\n" ++
        "\\[z^2\\]\n[^1]: first\n    **continued**\n\n    tail\n[^2]: next\n" ++
        "```math\n[^not]: x\n```\n\n# end";
    var doc = md.Document.init(t.allocator);
    defer doc.deinit();
    var whole = md.Document.init(t.allocator);
    defer whole.deinit();
    for (input, 0..) |ch, i| {
        try doc.append(&.{ch});
        try whole.replace(input[0 .. i + 1]);
        try t.expectEqualDeep(whole.blocks(), doc.blocks());
    }
    const blocks = doc.blocks();
    try t.expectEqual(@as(usize, 7), blocks.len);
    try t.expectEqual(md.Kind.math, blocks[1].kind);
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    try t.expectEqualStrings("$$\r\nx_a = a * b\r\n$$", try blocks[1].content(input, arena.allocator()));
    try t.expectEqual(md.Kind.math, blocks[2].kind);
    try t.expectEqualStrings("1", blocks[3].note_label.?.slice(input));
    try t.expectEqualStrings("[^1]: first\n    **continued**\n\n    tail", blocks[3].text.slice(input));
    try t.expectEqualStrings("2", blocks[4].note_label.?.slice(input));
    try t.expectEqual(md.Kind.code, blocks[5].kind);
    try t.expectEqual(md.Kind.heading, blocks[6].kind);
}
