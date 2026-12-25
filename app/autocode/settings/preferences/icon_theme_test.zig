//! EXT02 through the inventory: an icon theme package installs, resolves, and bad
//! resources are rejected before anything is published.
const std = @import("std");
const config = @import("../root.zig");
const registry = @import("autocode_extensions").registry;
const t = std.testing;
const gpa = t.allocator;
const io = t.io;
const Dir = std.Io.Dir;

const svg = "<svg viewBox=\"0 0 16 16\"><rect width=\"16\" height=\"16\" fill=\"#888\"/></svg>";

fn makePack(dir: Dir, icon_theme: []const u8, resource: []const u8) !void {
    try dir.createDirPath(io, "icon_themes/fixture/files");
    try dir.writeFile(io, .{ .sub_path = "extension.toml", .data =
        \\id = "icons"
        \\name = "Fixture Icons"
        \\version = "1.0.0"
        \\schema_version = 1
        \\icon_themes = ["icon_themes/fixture.json"]
        \\
    });
    try dir.writeFile(io, .{ .sub_path = "LICENSE", .data = "MIT\n" });
    try dir.writeFile(io, .{ .sub_path = "icon_themes/fixture.json", .data = icon_theme });
    try dir.writeFile(io, .{ .sub_path = "icon_themes/fixture/files/zig.svg", .data = resource });
    try dir.writeFile(io, .{ .sub_path = "icon_themes/fixture/files/unused.svg", .data = svg });
}

const theme_json =
    \\{"name":"Fixture","author":"A","themes":[{"name":"Fixture Dark","appearance":"dark",
    \\"file_suffixes":{"zig":"zig"},"file_icons":{"zig":{"path":"icon_themes/fixture/files/zig.svg"}}}]}
;

fn install(cfg: Dir, path: []const u8) !void {
    return registry.change(gpa, io, cfg, .{ .install = .{ .path = path } }, config.extension_themes.check);
}

test "an icon theme package installs only referenced resources and resolves by setting" {
    var source = t.tmpDir(.{});
    defer source.cleanup();
    var cfg = t.tmpDir(.{});
    defer cfg.cleanup();
    try makePack(source.dir, theme_json, svg);
    var buffer: [Dir.max_path_bytes]u8 = undefined;
    const path = buffer[0..try source.dir.realPath(io, &buffer)];
    try install(cfg.dir, path);
    try t.expectError(error.FileNotFound, cfg.dir.statFile(io, "extensions/installed/icons/icon_themes/fixture/files/unused.svg", .{}));

    try cfg.dir.writeFile(io, .{ .sub_path = "settings.json", .data = "{\"icon_theme\":\"Fixture Dark\"}" });
    var loaded = try config.Config.load(gpa, io, cfg.dir);
    defer loaded.deinit();
    const entry = loaded.iconTheme(.dark).?;
    const icon = config.icons.fileIcon(&entry.theme, null, "build.zig").?;
    try t.expectEqualStrings(svg, entry.pack.resource(icon.path).?);
    // A missing theme name leaves the host to choose the shipped default.
    var other = try config.Config.fromLayers(gpa, &.{.{ .settings = "{\"icon_theme\":\"Nope\"}" }});
    defer other.deinit();
    try t.expect(other.iconTheme(.dark) == null);
}

test "confirming or resetting icons preserves the other system side and JSONC" {
    var source = t.tmpDir(.{});
    defer source.cleanup();
    var cfg = t.tmpDir(.{});
    defer cfg.cleanup();
    try makePack(source.dir, theme_json, svg);
    var buffer: [Dir.max_path_bytes]u8 = undefined;
    try install(cfg.dir, buffer[0..try source.dir.realPath(io, &buffer)]);
    try cfg.dir.writeFile(io, .{ .sub_path = "settings.json", .data =
        \\{ // keep this comment
        \\  "icon_theme": {"mode":"system", "light":"Another Theme", "dark":null},
        \\}
    });
    var selected = try config.Config.saveIconTheme(gpa, io, cfg.dir, "Fixture Dark", .dark);
    defer selected.deinit();
    try t.expectEqualStrings("Fixture Dark", selected.iconTheme(.dark).?.theme.name);
    var cleared = try config.Config.saveIconTheme(gpa, io, cfg.dir, null, .dark);
    defer cleared.deinit();
    try t.expect(cleared.icon_theme_setting.pick(.dark) == null);
    try t.expectEqualStrings("Another Theme", cleared.icon_theme_setting.pick(.light).?);
    const saved = try cfg.dir.readFileAlloc(io, "settings.json", gpa, .limited(4096));
    defer gpa.free(saved);
    try t.expect(std.mem.indexOf(u8, saved, "// keep this comment") != null);
}

test "missing, unsafe or unrenderable icon resources reject the whole package" {
    var source = t.tmpDir(.{});
    defer source.cleanup();
    var cfg = t.tmpDir(.{});
    defer cfg.cleanup();
    var buffer: [Dir.max_path_bytes]u8 = undefined;
    const path = buffer[0..try source.dir.realPath(io, &buffer)];

    // The theme's only icon cannot render: there is nothing usable to install.
    try makePack(source.dir, theme_json, "<svg><script/></svg>");
    try t.expectError(error.InvalidIconTheme, install(cfg.dir, path));
    const escape =
        \\{"themes":[{"name":"X","appearance":"dark","file_icons":{"a":{"path":"../outside.svg"}}}]}
    ;
    try makePack(source.dir, escape, svg);
    try t.expectError(error.InvalidPackage, install(cfg.dir, path));
    const missing =
        \\{"themes":[{"name":"X","appearance":"dark","file_icons":{"a":{"path":"icon_themes/fixture/files/none.svg"}}}]}
    ;
    try makePack(source.dir, missing, svg);
    try t.expectError(error.FileNotFound, install(cfg.dir, path));
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try t.expectEqual(@as(usize, 0), (try registry.snapshot(arena.allocator(), io, cfg.dir)).len);
}

test "discovers Zed icon families and resolves explicit package-relative SVGs" {
    var source = t.tmpDir(.{});
    defer source.cleanup();
    var cfg = t.tmpDir(.{});
    defer cfg.cleanup();
    try makePack(source.dir, "{}", svg);
    try source.dir.writeFile(io, .{ .sub_path = "extension.toml", .data =
        \\id = "icons"
        \\name = "Zed Icons"
        \\version = "1.0.0"
        \\schema_version = 1
    });
    try source.dir.createDirPath(io, "icons/mocha");
    try source.dir.writeFile(io, .{ .sub_path = "icons/mocha/zig.svg", .data = svg });
    const family =
        \\{"themes":[{"name":"Mocha","appearance":"dark",
        \\"chevron_icons":{"collapsed":null,"expanded":null},
        \\"file_suffixes":{"zig":"zig"},"file_icons":{"zig":{"path":"./icons/mocha/zig.svg"}}}]}
    ;
    const theme_path = "icon_themes/fixture.json";
    try source.dir.writeFile(io, .{ .sub_path = theme_path, .data = family });
    var buffer: [Dir.max_path_bytes]u8 = undefined;
    const path = buffer[0..try source.dir.realPath(io, &buffer)];
    try install(cfg.dir, path);
    var loaded = try config.Config.load(gpa, io, cfg.dir);
    defer loaded.deinit();
    const entry = loaded.iconThemeNamed("Mocha") orelse return error.MissingIconTheme;
    try t.expect(config.icons.chevronIcon(&entry.theme, null, false) == null);
    const icon = config.icons.fileIcon(&entry.theme, null, "build.zig") orelse
        return error.MissingFileIcon;
    try t.expectEqualStrings(svg, entry.pack.resource(icon.path) orelse return error.MissingSvg);
    try registry.change(gpa, io, cfg.dir, .{ .uninstall = "icons" }, config.extension_themes.check);
    const traversal =
        \\{"themes":[{"name":"Mocha","appearance":"dark",
        \\"file_icons":{"zig":{"path":"./icons/../zig.svg"}}}]}
    ;
    try source.dir.writeFile(io, .{ .sub_path = theme_path, .data = traversal });
    try t.expectError(error.InvalidPackage, install(cfg.dir, path));
}
