//! Independent consumer tests for the public markdown package API.
const std = @import("std");
const markdown = @import("zigui_markdown");

const testing = std.testing;

fn expectBlocksEqual(expected: []const markdown.Block, actual: []const markdown.Block) !void {
    try testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |left, right| {
        try testing.expectEqual(left.kind, right.kind);
        try testing.expectEqual(left.text.start, right.text.start);
        try testing.expectEqual(left.text.end, right.text.end);
        try testing.expectEqual(left.level, right.level);
    }
}

test "public parser exposes bounded blocks and inline spans" {
    const input =
        "# Title\n\n" ++
        "para [site](https://example.test) and `code`\n\n" ++
        "> quote\n\n" ++
        "- item\n\n" ++
        "```zig\nconst x = 1;\n```\n\n" ++
        "| a | b |\n| --- | --- |\n| c | d |\n";
    var document = markdown.Document.init(testing.allocator);
    defer document.deinit();
    try document.replace(input);

    const blocks = document.blocks();
    try testing.expectEqual(@as(usize, 6), blocks.len);
    try testing.expectEqual(markdown.Kind.heading, blocks[0].kind);
    try testing.expectEqual(@as(u8, 1), blocks[0].level);
    try testing.expectEqualStrings("Title", blocks[0].text.slice(document.source()));
    try testing.expectEqual(markdown.Kind.paragraph, blocks[1].kind);
    try testing.expectEqual(markdown.Kind.quote, blocks[2].kind);
    try testing.expectEqual(markdown.Kind.list_item, blocks[3].kind);
    try testing.expectEqual(markdown.Kind.code, blocks[4].kind);
    try testing.expectEqualStrings("const x = 1;\n", blocks[4].text.slice(document.source()));
    try testing.expectEqual(markdown.Kind.table, blocks[5].kind);
    try testing.expectEqualStrings(
        "| a | b |\n| --- | --- |\n| c | d |",
        blocks[5].text.slice(document.source()),
    );

    var spans = document.inlines(blocks[1]);
    const link = spans.next() orelse return error.TestUnexpectedResult;
    try testing.expectEqual(markdown.InlineKind.link, link.kind);
    try testing.expectEqualStrings("site", link.text.slice(document.source()));
    try testing.expectEqualStrings("https://example.test", link.destination.?.slice(document.source()));
    try testing.expectEqualStrings("[site](https://example.test)", link.source.slice(document.source()));
    const code = spans.next() orelse return error.TestUnexpectedResult;
    try testing.expectEqual(markdown.InlineKind.code, code.kind);
    try testing.expectEqualStrings("code", code.text.slice(document.source()));
    try testing.expectEqualStrings("`code`", code.source.slice(document.source()));
    try testing.expect(spans.next() == null);
}

test "append matches one-shot parsing and preserves the stable prefix" {
    const input = "# Heading\n\nfirst paragraph\n\n```\nchunked\n```\n\n| x | y |\n| --- | --- |\n| 1 | 2 |\n";
    var expected = markdown.Document.init(testing.allocator);
    defer expected.deinit();
    try expected.replace(input);

    var streamed = markdown.Document.init(testing.allocator);
    defer streamed.deinit();
    var index: usize = 0;
    while (index < input.len) : (index += 1) {
        try streamed.append(input[index .. index + 1]);
    }
    try testing.expectEqualStrings(input, streamed.source());
    try expectBlocksEqual(expected.blocks(), streamed.blocks());

    // A later chunk may extend the final paragraph, but earlier ranges remain identical.
    const stable = "# Heading\n\nfirst paragraph\n";
    var document = markdown.Document.init(testing.allocator);
    defer document.deinit();
    try document.append(stable);
    try testing.expectEqual(@as(usize, 2), document.blocks().len);
    const before = document.blocks()[0];
    try document.append("continued\n");
    const after = document.blocks();
    try testing.expectEqual(@as(usize, 2), after.len);
    try testing.expectEqualDeep(before, after[0]);
    try testing.expectEqualStrings("first paragraph\ncontinued", after[1].text.slice(document.source()));
}
