//! Independent consumer tests for the public markdown package API.
const std = @import("std");
const markdown = @import("zigui_markdown");

const testing = std.testing;

test {
    _ = @import("extensions.zig");
}

fn expectBlocksEqual(expected: []const markdown.Block, actual: []const markdown.Block) !void {
    try testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |left, right| {
        try testing.expectEqualDeep(left, right);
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

test "strong spans use source bytes across streamed Chinese prose and list items" {
    var doc = markdown.Document.init(testing.allocator);
    defer doc.deinit();
    try doc.append("我擅长**排查故障*");
    var pending = doc.inlines(doc.blocks()[0]);
    try testing.expect(pending.next() == null);
    try doc.append("*。\n- **审查代码**：检查 __边界__ 和 `**示例**`。");
    var prose = doc.inlines(doc.blocks()[0]);
    const bold = prose.next().?;
    try testing.expectEqual(markdown.InlineKind.strong, bold.kind);
    try testing.expectEqualStrings("**排查故障**", bold.source.slice(doc.source()));
    try testing.expectEqualStrings("排查故障", bold.text.slice(doc.source()));
    var list = doc.inlines(doc.blocks()[1]);
    try testing.expectEqualStrings("审查代码", list.next().?.text.slice(doc.source()));
    try testing.expectEqualStrings("边界", list.next().?.text.slice(doc.source()));
    const code = list.next().?;
    try testing.expectEqual(markdown.InlineKind.code, code.kind);
    try testing.expectEqualStrings("**示例**", code.text.slice(doc.source()));
    try testing.expect(list.next() == null);
}

test "strong delimiters ignore escapes, identifier underscores and opaque contents" {
    const literal = "\\*\\*literal\\*\\* a__b__c **** ** spaced **";
    var plain = markdown.InlineIterator.init(literal);
    for (0..4) |_| try testing.expectEqual(markdown.InlineKind.escape, plain.next().?.kind);
    try testing.expect(plain.next() == null);
    const input = "**用 `**` 和 [链接](a**b)**，**未完成 `code`";
    var spans = markdown.InlineIterator.init(input);
    try testing.expectEqualStrings("用 `**` 和 [链接](a**b)", spans.next().?.text.slice(input));
    try testing.expectEqualStrings("code", spans.next().?.text.slice(input));
    try testing.expect(spans.next() == null);
    var doc = markdown.Document.init(testing.allocator);
    defer doc.deinit();
    try doc.replace("```\n**literal**\n```");
    var fenced = doc.inlines(doc.blocks()[0]);
    try testing.expect(fenced.next() == null);
}

test "variable code fences, nested styles and destinations are bounded by their own delimiters" {
    const input = "***标题*** ~~obsolete~~ `` `x` `` [a](a(b) \"x\") ![b](<two words>) " ++
        "<https://example.test/path> `incomplete";
    var it = markdown.InlineIterator.init(input);
    try testing.expectEqual(markdown.InlineKind.strong_emphasis, it.next().?.kind);
    try testing.expectEqual(markdown.InlineKind.strike, it.next().?.kind);
    try testing.expectEqualStrings("`x`", it.next().?.text.slice(input));
    try testing.expectEqualStrings("a(b)", it.next().?.destination.?.slice(input));
    const image = it.next().?;
    try testing.expectEqual(markdown.InlineKind.image, image.kind);
    try testing.expectEqualStrings("two words", image.destination.?.slice(input));
    try testing.expectEqualStrings("https://example.test/path", it.next().?.text.slice(input));
    try testing.expect(it.next() == null);
}

test "tables distinguish escaped separators and variable-width code from empty cells" {
    const tables = markdown.tables;
    var row = tables.Cells.init("| a\\|b || ``a`|b`` | `no closer | tail\\| ");
    for ([_][]const u8{ "a\\|b", "", "``a`|b``", "`no closer", "tail\\|" }) |expected|
        try testing.expectEqualStrings(expected, row.next().?);
    try testing.expect(row.next() == null);
    try testing.expectEqual(tables.Alignment.center, tables.alignment(":---:").?);
    try testing.expectEqual(tables.Alignment.right, tables.alignment("---:").?);
    try testing.expect(tables.columns("`a|b`", "---") == null);
    try testing.expect(tables.columns("a|b", "---") == null);
    try testing.expectEqual(@as(usize, 2), tables.columns("a|b", "---|---").?);
}

const mixed = "Title\r\n===\r\n\r\n---\n\n3. item\n   - [X] **checked**\n\n" ++
    "a|b\n:---|---:\n``x|y``|z\n\n~~~\n# unchanged\n~~~\n\nend";

test "one-byte streams preserve headings, breaks, tasks and table ranges" {
    var whole = markdown.Document.init(testing.allocator);
    defer whole.deinit();
    var streaming = markdown.Document.init(testing.allocator);
    defer streaming.deinit();
    for (mixed, 0..) |byte, index| {
        try streaming.append(&.{byte});
        try whole.replace(mixed[0 .. index + 1]);
        try expectBlocksEqual(whole.blocks(), streaming.blocks());
    }
    const blocks = streaming.blocks();
    try testing.expectEqual(markdown.Kind.heading, blocks[0].kind);
    try testing.expectEqual(markdown.Kind.thematic_break, blocks[1].kind);
    try testing.expectEqualStrings("3.", blocks[2].marker.?.slice(mixed));
    try testing.expect(blocks[3].checked.? and blocks[3].indent == 3);
    try testing.expectEqual(markdown.Kind.table, blocks[4].kind);
    try testing.expectEqualStrings("# unchanged\n", blocks[5].text.slice(mixed));
}

test "fuzz incremental blocks and borrowed inline ranges" {
    try testing.fuzz({}, verifyFragments, .{});
}

fn verifyFragments(_: void, smith: *testing.Smith) !void {
    var buf: [2048]u8 = undefined;
    const input = buf[0..smith.sliceWithHash(&buf, 1)];
    const split = smith.valueWithHash(u16, 2) % (input.len + 1);
    var whole = markdown.Document.init(testing.allocator);
    defer whole.deinit();
    var streamed = markdown.Document.init(testing.allocator);
    defer streamed.deinit();
    try whole.replace(input);
    try streamed.append(input[0..split]);
    try streamed.append(input[split..]);
    try expectBlocksEqual(whole.blocks(), streamed.blocks());
    for (streamed.blocks()) |block| {
        var it = streamed.inlines(block);
        var end = block.text.start;
        while (it.next()) |span| {
            try testing.expect(span.source.start >= end and span.source.end <= block.text.end);
            try testing.expect(span.text.start >= span.source.start and
                span.text.end <= span.source.end and span.text.start <= span.text.end);
            end = span.source.end;
        }
    }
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

fn expectContent(
    doc: *const markdown.Document,
    index: usize,
    kind: markdown.Kind,
    indent: u8,
    depth: u8,
    text: []const u8,
) !void {
    const block = doc.blocks()[index];
    try testing.expectEqual(kind, block.kind);
    try testing.expectEqual(indent, block.indent);
    try testing.expectEqual(depth, block.quote_depth);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings(text, try block.content(doc.source(), arena.allocator()));
}

test "nested ordered tasks keep lazy prose and multiple paragraphs at the hanging indent" {
    const input = "10) outer\n" ++
        "    - [ ] middle\n" ++
        "      2. [X] inner\n" ++
        "         wrapped **text**\nlazy line\n\n" ++
        "         second\n         paragraph\n\n" ++
        "      middle again\nwrapped\n\n" ++
        "    outer again\n\n" ++
        "11. sibling\nlazy sibling\n\n" ++
        "outside";
    var doc = markdown.Document.init(testing.allocator);
    defer doc.deinit();
    try doc.replace(input);
    try testing.expectEqual(10, doc.blocks().len);
    try expectContent(&doc, 0, .list_item, 0, 0, "outer");
    try testing.expectEqualStrings("10)", doc.blocks()[0].marker.?.slice(input));
    try expectContent(&doc, 1, .list_item, 4, 0, "middle");
    try testing.expect(!doc.blocks()[1].checked.?);
    try expectContent(&doc, 2, .list_item, 6, 0, "inner");
    try testing.expectEqualStrings("2.", doc.blocks()[2].marker.?.slice(input));
    try testing.expect(doc.blocks()[2].checked.?);
    try expectContent(&doc, 3, .paragraph, 9, 0, "wrapped **text**\nlazy line");
    try expectContent(&doc, 4, .paragraph, 9, 0, "second\nparagraph");
    try expectContent(&doc, 5, .paragraph, 6, 0, "middle again\nwrapped");
    try expectContent(&doc, 6, .paragraph, 4, 0, "outer again");
    try expectContent(&doc, 7, .list_item, 0, 0, "sibling");
    try expectContent(&doc, 8, .paragraph, 4, 0, "lazy sibling");
    try expectContent(&doc, 9, .paragraph, 0, 0, "outside");
    try testing.expectEqualStrings(input, doc.source());
}

test "quote bars and list markers nest in either order around headings and continuations" {
    const input = "> outer\n>> inner\n" ++
        "> > 3. [x] ordered\n> >    continuation\n> > lazy\n> >\n" ++
        "> >    - child\n> >      > ### Title ###\n" ++
        "> >      > quoted\n> >      > again\n" ++
        "> back\n\n- > child quote\n  > > deeper\n" ++
        "  > Header\n  > ======\n\n# outside";
    var doc = markdown.Document.init(testing.allocator);
    defer doc.deinit();
    try doc.replace(input);
    try testing.expectEqual(13, doc.blocks().len);
    try expectContent(&doc, 0, .quote, 0, 1, "outer");
    try expectContent(&doc, 1, .quote, 0, 2, "inner");
    try testing.expectEqualStrings("inner", doc.blocks()[1].text.slice(input));
    try expectContent(&doc, 2, .list_item, 0, 2, "ordered");
    try testing.expect(doc.blocks()[2].checked.?);
    try expectContent(&doc, 3, .paragraph, 3, 2, "continuation\nlazy");
    try expectContent(&doc, 4, .list_item, 3, 2, "child");
    try expectContent(&doc, 5, .heading, 5, 3, "Title");
    try testing.expectEqual(3, doc.blocks()[5].level);
    try expectContent(&doc, 6, .quote, 5, 3, "quoted\nagain");
    try expectContent(&doc, 7, .quote, 0, 1, "back");
    try expectContent(&doc, 8, .list_item, 0, 0, "");
    try expectContent(&doc, 9, .quote, 2, 1, "child quote");
    try expectContent(&doc, 10, .quote, 2, 2, "deeper");
    try expectContent(&doc, 11, .heading, 2, 1, "Header");
    try testing.expectEqual(1, doc.blocks()[11].level);
    try expectContent(&doc, 12, .heading, 0, 0, "outside");
}

test "list bodies can introduce headings, lazy quoted prose and nested lists inline" {
    const input = "- # Heading\n- > 12) [ ] task\n  >     text\n      lazy\n" ++
        "\n  >     - nested\n\n\t- tab\n\t  next\n\nroot";
    var doc = markdown.Document.init(testing.allocator);
    defer doc.deinit();
    try doc.replace(input);
    try testing.expectEqual(9, doc.blocks().len);
    try expectContent(&doc, 0, .list_item, 0, 0, "");
    try expectContent(&doc, 1, .heading, 2, 0, "Heading");
    try expectContent(&doc, 2, .list_item, 0, 0, "");
    try expectContent(&doc, 3, .list_item, 2, 1, "task");
    try expectContent(&doc, 4, .paragraph, 6, 1, "text\nlazy");
    try expectContent(&doc, 5, .list_item, 6, 1, "nested");
    try expectContent(&doc, 6, .list_item, 4, 0, "tab");
    try expectContent(&doc, 7, .paragraph, 6, 0, "next");
    try expectContent(&doc, 8, .paragraph, 0, 0, "root");
}

const containers = "intro\n\n> - [ ] outer\r\n>   2) task\r\n" ++
    ">      body\r\nlazy\r\n>\r\n>      again\r\n" ++
    ">      > ~~~~ zig{.numberLines} title=demo\r\n" ++
    ">      > const a = 1;\r\n>      >   > literal\r\n>      >\r\n" ++
    ">      > ~~~\r\n>      > ~~~~~\r\n>   - sibling\n" ++
    "\n1. ```c++ extra\n   a\n   b\n   ```\n" ++
    "\n> > ```{#no-language}\n> > only\n> > ```\n\nend";

test "nested fences retain literal syntax, CRLF, final newlines and language ranges" {
    var doc = markdown.Document.init(testing.allocator);
    defer doc.deinit();
    try doc.replace(containers);
    try testing.expectEqual(11, doc.blocks().len);
    try expectContent(&doc, 3, .paragraph, 5, 1, "body\r\nlazy");
    try expectContent(&doc, 4, .paragraph, 5, 1, "again");
    try expectContent(&doc, 5, .code, 5, 2, "const a = 1;\r\n  > literal\r\n\r\n~~~\r\n");
    try testing.expectEqualStrings("zig", doc.blocks()[5].language.?.slice(containers));
    var spans = doc.inlines(doc.blocks()[5]);
    try testing.expect(spans.next() == null);
    try expectContent(&doc, 6, .list_item, 2, 1, "sibling");
    try expectContent(&doc, 7, .list_item, 0, 0, "");
    try expectContent(&doc, 8, .code, 3, 0, "a\nb\n");
    try testing.expectEqualStrings("c++", doc.blocks()[8].language.?.slice(containers));
    try expectContent(&doc, 9, .code, 0, 2, "only\n");
    try testing.expect(doc.blocks()[9].language == null);
    try testing.expectEqualStrings("only\n", doc.blocks()[9].text.slice(containers));
    try expectContent(&doc, 10, .paragraph, 0, 0, "end");
    try testing.expectEqualStrings(containers, doc.source());
}

test "every stream split preserves container state, setext, tables and fenced code" {
    const input = containers ++ "\n\n- > - # H\n    > title\n    > ---\n\n" ++
        "a|b\n---|---\n1|2\n\n> ```zig\n> # unfinished\n# outside\n" ++
        "\n- item\n  ```\n  open\n    more";
    var whole = markdown.Document.init(testing.allocator);
    defer whole.deinit();
    var streamed = markdown.Document.init(testing.allocator);
    defer streamed.deinit();
    try whole.replace(input);
    for (0..input.len + 1) |split| {
        try streamed.replace(input[0..split]);
        try streamed.append(input[split..]);
        try expectBlocksEqual(whole.blocks(), streamed.blocks());
    }
    try streamed.replace("");
    for (input, 0..) |byte, index| {
        try streamed.append(&.{byte});
        try whole.replace(input[0 .. index + 1]);
        try expectBlocksEqual(whole.blocks(), streamed.blocks());
    }
    const n = streamed.blocks().len;
    try expectContent(&streamed, n - 4, .code, 0, 1, "# unfinished\n");
    try expectContent(&streamed, n - 3, .heading, 0, 0, "outside");
    try expectContent(&streamed, n - 1, .code, 2, 0, "open\n  more");
}

test "deep prefixes saturate without eating payload or changing later root blocks" {
    const bars: [256]u8 = @splat('>');
    const spaces: [300]u8 = @splat(' ');
    var doc = markdown.Document.init(testing.allocator);
    defer doc.deinit();
    try doc.append(&bars);
    try doc.append("literal\n\n");
    try doc.append(&spaces);
    try doc.append("- [x] deepest\n\n# root");
    try testing.expectEqual(3, doc.blocks().len);
    try expectContent(&doc, 0, .quote, 0, 255, ">literal");
    try expectContent(&doc, 1, .list_item, 255, 0, "deepest");
    try testing.expect(doc.blocks()[1].checked.?);
    try expectContent(&doc, 2, .heading, 0, 0, "root");
}

test "quoted tables expose normalized header, separator and rows to table consumers" {
    const input = "> - item\n>   a|b\n>   :---|---:\n>   1|2\n\nend";
    var doc = markdown.Document.init(testing.allocator);
    defer doc.deinit();
    try doc.replace(input);
    try testing.expectEqual(3, doc.blocks().len);
    try expectContent(&doc, 1, .table, 2, 1, "a|b\n:---|---:\n1|2");
    try expectContent(&doc, 2, .paragraph, 0, 0, "end");
}

test "blank quote bars stay in a fence but an unquoted blank ends the container" {
    const input = "> ```zig\n> first\n>\n>   second\n\noutside\n\n" ++
        "- item\n  ~~~\n  value\n- sibling";
    var doc = markdown.Document.init(testing.allocator);
    defer doc.deinit();
    try doc.replace(input);
    try testing.expectEqual(5, doc.blocks().len);
    try expectContent(&doc, 0, .code, 0, 1, "first\n\n  second\n");
    try expectContent(&doc, 1, .paragraph, 0, 0, "outside");
    try expectContent(&doc, 2, .list_item, 0, 0, "item");
    try expectContent(&doc, 3, .code, 2, 0, "value\n");
    try expectContent(&doc, 4, .list_item, 0, 0, "sibling");
}
