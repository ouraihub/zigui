//! Icon theme parsing and Rust `FileIcons` lookup order.
const std = @import("std");
const icons = @import("root.zig");
const t = std.testing;

const family =
    \\{"name":"Fixture","author":"A","themes":[{"name":"Fixture Dark","appearance":"dark",
    \\"directory_icons":{"collapsed":"icons/folder.svg","expanded":"icons/folder-open.svg"},
    \\"named_directory_icons":{"src":{"collapsed":"icons/src.svg","expanded":"icons/src-open.svg"}},
    \\"chevron_icons":{"collapsed":"icons/right.svg","expanded":"icons/down.svg"},
    \\"file_stems":{"eslint.config.js":"eslint","Makefile":"make"},
    \\"file_suffixes":{"js":"js","module.js":"angular","stories.tsx":"storybook","zshrc":"shell","json":"json"},
    \\"file_icons":{"eslint":{"path":"icons/eslint.svg"},"make":{"path":"icons/make.svg"},
    \\"js":{"path":"icons/js.svg"},"angular":{"path":"icons/angular.svg"},
    \\"storybook":{"path":"icons/storybook.svg"},"shell":{"path":"icons/shell.svg"},
    \\"json":{"path":"icons/json.svg"},"default":{"path":"icons/file.svg"}}}]}
;

fn parse(arena: std.mem.Allocator, source: []const u8) ![]icons.Theme {
    const root = try std.json.parseFromSliceLeaky(std.json.Value, arena, source, .{});
    return icons.parseFamily(arena, root, "fixture");
}

fn path(theme: *const icons.Theme, name: []const u8) []const u8 {
    return (icons.fileIcon(theme, null, name) orelse return "").path;
}

test "file lookup follows the Rust order: name, suffix chain, multi-part, hidden, extension" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const theme = &(try parse(arena.allocator(), family))[0];
    try t.expectEqualStrings("icons/eslint.svg", path(theme, "eslint.config.js"));
    try t.expectEqualStrings("icons/make.svg", path(theme, "Makefile"));
    try t.expectEqualStrings("icons/angular.svg", path(theme, "auth.module.js"));
    try t.expectEqualStrings("icons/storybook.svg", path(theme, "Button.stories.tsx"));
    try t.expectEqualStrings("icons/shell.svg", path(theme, ".zshrc"));
    try t.expectEqualStrings("icons/json.svg", path(theme, ".data.json"));
    try t.expectEqualStrings("icons/js.svg", path(theme, "index.js"));
    try t.expectEqualStrings("icons/file.svg", path(theme, "notes.unknown"));
    try t.expectEqualStrings(
        "icons/src-open.svg",
        icons.folderIcon(theme, null, "src", true).?.path,
    );
    try t.expectEqualStrings(
        "icons/folder.svg",
        icons.folderIcon(theme, null, "lib", false).?.path,
    );
    try t.expectEqualStrings("icons/down.svg", icons.chevronIcon(theme, null, true).?.path);
}

test "missing keys fall back to the built-in theme" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fallback = &(try parse(a, family))[0];
    const sparse = &(try parse(a,
        \\{"themes":[{"name":"Sparse","appearance":"light","file_suffixes":{"rs":"rust"},
        \\"file_icons":{"rust":{"path":"r.svg"}}}]}
    ))[0];
    try t.expectEqualStrings("r.svg", icons.fileIcon(sparse, fallback, "main.rs").?.path);
    const js = icons.fileIcon(sparse, fallback, "index.js").?;
    try t.expectEqual(fallback, js.theme);
    try t.expectEqualStrings(
        "icons/folder.svg",
        icons.folderIcon(sparse, fallback, "lib", false).?.path,
    );
}

test "rejects unsafe paths and dangling keys" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const bad = [_][]const u8{
        \\{"themes":[{"name":"X","appearance":"dark","file_icons":{"a":{"path":"../x.svg"}}}]}
        ,
        \\{"themes":[{"name":"X","appearance":"dark","file_icons":{"a":{"path":"C:/x.svg"}}}]}
        ,
        \\{"themes":[{"name":"X","appearance":"dark","file_icons":{"a":{"path":"/x.svg"}}}]}
        ,
        \\{"themes":[{"name":"X","appearance":"dark","file_suffixes":{"js":"missing"}}]}
        ,
        \\{"themes":[{"name":"X","appearance":"dim"}]}
        ,
    };
    for (bad) |source| try t.expectError(error.InvalidIconTheme, parse(arena.allocator(), source));
}

test "parses the shipped Symbols family" {
    const file = "examples/extensions/symbols/icon_themes/symbols/icon_theme.json";
    const bytes = try std.Io.Dir.cwd().readFileAlloc(t.io, file, t.allocator, .limited(4 << 20));
    defer t.allocator.free(bytes);
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const themes = try parse(arena.allocator(), bytes);
    try t.expectEqual(@as(usize, 2), themes.len);
    try t.expectEqualStrings("icon_themes/symbols/files/zig.svg", path(&themes[0], "build.zig"));
}
