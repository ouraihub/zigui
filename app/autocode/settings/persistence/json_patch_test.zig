//! Theme confirmation edits JSONC in place and leaves rejected settings untouched.
const std = @import("std");
const settings = @import("../root.zig");
const t = std.testing;
const file = "settings.json";
const dark = settings.dark_theme_name;
const light = settings.light_theme_name;

fn expectFile(dir: std.Io.Dir, expected: []const u8) !void {
    const actual = try dir.readFileAlloc(t.io, file, t.allocator, .limited(4096));
    defer t.allocator.free(actual);
    try t.expectEqualStrings(expected, actual);
}

test "confirmation patches only the theme values and preserves the other appearance" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir;
    const source = "\xef\xbb\xbf" ++
        \\// keep this comment
        \\{"th\u0065me" : {"dark": "Night", /* keep */ "mode":"system", "light": "Day",},
        \\ "lsp":{"zls":{"binary":{"path":"zls-custom"},"settings":{"nested":[1,2,]},},},
        \\ "unknown": {"theme":"untouched", "list":[1,2,],}, "buffer_font_size":17,}
    ;
    try dir.writeFile(t.io, .{ .sub_path = file, .data = source });
    var saved = try settings.Config.saveTheme(t.allocator, t.io, dir, dark, .dark, .dark);
    defer saved.deinit();
    try expectFile(dir, "\xef\xbb\xbf" ++
        \\// keep this comment
        \\{"th\u0065me" : {"dark": "autocode Dark", /* keep */ "mode":"system", "light": "Day",},
        \\ "lsp":{"zls":{"binary":{"path":"zls-custom"},"settings":{"nested":[1,2,]},},},
        \\ "unknown": {"theme":"untouched", "list":[1,2,],}, "buffer_font_size":17,}
    );
    var other = try settings.Config.saveTheme(t.allocator, t.io, dir, light, .light, .dark);
    defer other.deinit();
    var reloaded = try settings.Config.load(t.allocator, t.io, dir);
    defer reloaded.deinit();
    try t.expectEqualStrings(light, reloaded.configuredThemeName(.dark));
    try expectFile(dir, "\xef\xbb\xbf" ++
        \\// keep this comment
        \\{"th\u0065me" : {"dark": "autocode Dark", /* keep */ "mode":"light", "light": "autocode Light",},
        \\ "lsp":{"zls":{"binary":{"path":"zls-custom"},"settings":{"nested":[1,2,]},},},
        \\ "unknown": {"theme":"untouched", "list":[1,2,],}, "buffer_font_size":17,}
    );
}

test "confirmation creates missing settings and refuses malformed or stale choices" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir;
    var created = try settings.Config.saveTheme(t.allocator, t.io, dir, light, .light, .dark);
    defer created.deinit();
    const source = "{\"theme\": \"autocode Light\"}\n";
    try expectFile(dir, source);
    try t.expectError(error.ThemeUnavailable, settings.Config.saveTheme(
        t.allocator,
        t.io,
        dir,
        "Missing theme",
        .dark,
        .dark,
    ));
    try expectFile(dir, source);
    const invalid = "{\"theme\": \"autocode Light\" /* unfinished";
    try dir.writeFile(t.io, .{ .sub_path = file, .data = invalid });
    try t.expectError(error.InvalidJson, settings.Config.saveTheme(
        t.allocator,
        t.io,
        dir,
        dark,
        .dark,
        .dark,
    ));
    try expectFile(dir, invalid);
}
