//! Independent consumer tests for the public TOML subset package.
const std = @import("std");
const toml = @import("zigui_toml");
const t = std.testing;

test "parses a Zed extension manifest shape" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const root = try toml.parse(arena.allocator(),
        \\id = "zig" # trailing comment
        \\authors = ["Allan Calix <contact@acx.dev>",]
        \\schema_version = 1
        \\
        \\[language_servers.zls]
        \\name = "zls"
        \\languages = [
        \\  "Zig",
        \\]
        \\
        \\[grammars.zig]
        \\commit = 'literal\no-escape'
        \\
        \\[[brackets]]
        \\start = "{"
        \\close = true
        \\[[brackets]]
        \\start = "\u00e9"
        \\inline = { a.b = -1_000, c = [] }
    );
    const zls = root.object.get("language_servers").?.object.get("zls").?;
    try t.expectEqualStrings("Zig", zls.object.get("languages").?.array.items[0].string);
    try t.expectEqual(@as(i64, 1), root.object.get("schema_version").?.integer);
    const grammar = root.object.get("grammars").?.object.get("zig").?;
    try t.expectEqualStrings("literal\\no-escape", grammar.object.get("commit").?.string);
    const brackets = root.object.get("brackets").?.array.items;
    try t.expectEqual(@as(usize, 2), brackets.len);
    try t.expect(brackets[0].object.get("close").?.bool);
    try t.expectEqualStrings("é", brackets[1].object.get("start").?.string);
    const nested = brackets[1].object.get("inline").?.object.get("a").?;
    try t.expectEqual(@as(i64, -1000), nested.object.get("b").?.integer);
}

test "parses the zed-extensions/zig language config" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const root = try toml.parse(arena.allocator(),
        \\name = "Zig"
        \\path_suffixes = ["zig", "zon"]
        \\line_comments = ["// ", "/// ", "//! "]
        \\brackets = [
        \\    { start = "{", end = "}", close = true, newline = true },
        \\    { start = "'", end = "'", close = true, newline = false, not_in = ["string", "comment"] },
        \\]
        \\
    );
    const brackets = root.object.get("brackets").?.array.items;
    try t.expectEqualStrings("comment", brackets[1].object.get("not_in").?.array.items[1].string);
    try t.expectEqualStrings("zon", root.object.get("path_suffixes").?.array.items[1].string);
}

test "rejects duplicates and syntax outside the subset" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const bad = [_][]const u8{
        "a = 1\na = 2",
        "[x]\n[x]",
        "a = 1.5",
        "a = 1979-05-27",
        "a = \"\"\"multi\"\"\"",
        "a = \"unterminated",
        "a = 01",
        "a = 1 b = 2",
        "a.b = 1\na = 2",
        "= 1",
        "a = \"\xff\"",
    };
    for (bad) |source| {
        try t.expectError(error.InvalidToml, toml.parse(arena.allocator(), source));
    }
}
