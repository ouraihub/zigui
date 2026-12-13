//! Extension management and bundled catalog integration through the workbench host.
const std = @import("std");
const settings = @import("autocode_settings");
const page_mod = @import("autocode_shell").extensions_page;
const bundled = @import("extension_catalog.zig").bundled;
const Host = @import("extension_host.zig").Host;

test "page requests install themes, report failures, and update inventory" {
    const t = std.testing;
    var source = t.tmpDir(.{});
    defer source.cleanup();
    var config = t.tmpDir(.{});
    defer config.cleanup();
    try source.dir.createDirPath(t.io, "themes");
    try source.dir.writeFile(t.io, .{ .sub_path = "extension.toml", .data =
        \\id = "moon"
        \\name = "Moon"
        \\version = "1.0.0"
        \\schema_version = 1
        \\description = "Night colors"
        \\authors = ["A <a@example.test>", "B"]
        \\
    });
    try source.dir.writeFile(t.io, .{ .sub_path = "LICENSE", .data = "MIT\n" });
    try source.dir.writeFile(t.io, .{
        .sub_path = "themes/moon.json",
        .data = "{\"themes\":[{\"name\":\"Moon\",\"appearance\":\"dark\",\"style\":{}}]}",
    });
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = buffer[0..try source.dir.realPath(t.io, &buffer)];

    var host: Host = .init(t.allocator, t.io, config.dir);
    defer host.deinit();
    var page: page_mod.Page = .{};
    defer page.deinit();
    host.refresh(&page, .en);
    try t.expectEqual(@as(usize, 0), page.rows.len);
    try t.expect(host.handle(&page, .en, .import, null) == null);
    try t.expectEqual(@as(usize, 0), page.rows.len);
    var installed = host.handle(&page, .en, .import, path) orelse return error.ImportFailed;
    defer installed.config.deinit();
    try t.expectEqualStrings("moon", installed.theme.?.id());
    try t.expectEqual(@as(usize, 1), page.rows.len);
    try t.expectEqualStrings("A, B", page.rows[0].authors);
    try t.expect(page.rows[0].enabled);

    // Startup uses the validated snapshot, even if the on-disk copy changes before projection.
    // A later explicit refresh rechecks disk, and the page does not borrow the config arena.
    const license = "extensions/installed/moon/LICENSE";
    {
        var startup = try settings.Config.load(t.allocator, t.io, config.dir);
        defer startup.deinit();
        try config.dir.writeFile(t.io, .{ .sub_path = license, .data = "MIT changed\n" });
        host.projectStartup(&page, .en, &startup);
    }
    try t.expectEqual(@as(usize, 1), page.rows.len);
    try t.expectEqualStrings("moon", page.rows[0].id);
    try t.expectEqualStrings("Moon", page.rows[0].name);
    try t.expectEqualStrings("1.0.0", page.rows[0].version);
    try t.expectEqualStrings("Night colors", page.rows[0].description);
    try t.expectEqualStrings("A, B", page.rows[0].authors);
    try t.expect(page.rows[0].themes and page.rows[0].failure == null);
    host.refresh(&page, .en);
    try t.expectEqualStrings("InvalidPackage", page.rows[0].failure.?);
    {
        var startup = try settings.Config.load(t.allocator, t.io, config.dir);
        defer startup.deinit();
        host.projectStartup(&page, .en, &startup);
    }
    try t.expectEqualStrings("InvalidPackage", page.rows[0].failure.?);
    try config.dir.writeFile(t.io, .{ .sub_path = license, .data = "MIT\n" });
    try t.expect(host.handle(&page, .en, .import, path) == null);
    try t.expectEqualStrings("Action failed: AlreadyInstalled", page.notice.?);
    var disabled = host.handle(&page, .en, .{ .disable = page.rows[0].id }, null) orelse
        return error.DisableFailed;
    defer disabled.config.deinit();
    try t.expect(!page.rows[0].enabled);
    var removed = host.handle(&page, .en, .{ .uninstall = page.rows[0].id }, null) orelse
        return error.UninstallFailed;
    defer removed.config.deinit();
    try t.expectEqual(@as(usize, 0), page.rows.len);
}

test "bundled Zig installs as a language and disable and uninstall remove its definitions" {
    const t = std.testing;
    var config = t.tmpDir(.{});
    defer config.cleanup();
    var host: Host = .init(t.allocator, t.io, config.dir);
    defer host.deinit();
    // The same pinned source files that the release installs beside the executable.
    host.bundled_paths[1] = "examples/extensions/zig";
    var page: page_mod.Page = .{};
    defer page.deinit();
    host.refresh(&page, .en);
    try t.expect(page.rows.len == 1 and page.rows[0].languages and !page.rows[0].installed);
    var result = host.handle(&page, .en, .{ .install = "zig" }, null) orelse
        return error.CatalogInstallFailed;
    defer result.config.deinit();
    try t.expect(result.theme == null and page.rows[0].installed and page.rows[0].enabled);
    try expectZig(&result.config, true);
    var disabled = host.handle(&page, .en, .{ .disable = "zig" }, null) orelse
        return error.DisableFailed;
    defer disabled.config.deinit();
    try t.expect(page.rows[0].languages and !page.rows[0].enabled);
    try expectZig(&disabled.config, false);
    var enabled = host.handle(&page, .en, .{ .enable = "zig" }, null) orelse
        return error.EnableFailed;
    defer enabled.config.deinit();
    try expectZig(&enabled.config, true);
    var removed = host.handle(&page, .en, .{ .uninstall = "zig" }, null) orelse
        return error.UninstallFailed;
    defer removed.config.deinit();
    try expectZig(&removed.config, false);
    try t.expect(page.rows.len == 1 and page.rows[0].languages and !page.rows[0].installed);
}

fn expectZig(config: *const settings.Config, enabled: bool) !void {
    const t = std.testing;
    for ([_][]const u8{ "src/main.zig", "build.zig.zon" }) |path| {
        const definition = config.languages.match(path);
        try t.expectEqual(enabled, definition != null);
        if (definition) |active| {
            try t.expectEqualStrings("Zig", active.definition.name);
            try t.expect(active.query != null);
        }
    }
    try t.expect(config.languages.match("zig.txt") == null);
}

test "bundled PlatformIO highlights only platformio.ini" {
    const t = std.testing;
    var config = t.tmpDir(.{});
    defer config.cleanup();
    var host: Host = .init(t.allocator, t.io, config.dir);
    defer host.deinit();
    for (bundled, &host.bundled_paths) |item, *path| {
        if (std.mem.eql(u8, item.row.id, "platformio")) path.* = "examples/extensions/platformio";
    }
    var page: page_mod.Page = .{};
    defer page.deinit();
    host.refresh(&page, .en);
    try t.expect(page.rows.len == 1 and page.rows[0].languages and !page.rows[0].installed);
    var installed = host.handle(&page, .en, .{ .install = "platformio" }, null) orelse return error.PlatformIoInstallFailed;
    defer installed.config.deinit();
    const entry = installed.config.matchLanguage("firmware/PLATFORMIO.INI") orelse return error.MissingPlatformIo;
    try t.expectEqualStrings("PlatformIO", entry.definition.name);
    try t.expect(installed.config.languages.match("project.ini") == null);
    const query = entry.query orelse return error.MissingPlatformIoQuery;
    const text = "# 示例\r\n[platformio]\r\n[env:uno]\r\nplatform = atmelavr\r\n" ++
        "monitor_speed = 115200\r\nlib_deps = https://example.test/lib\r\n" ++
        "lib_archive = yes\r\nbuild_flags = ${common.flags}\r\n";
    const spans = try query.highlight(t.allocator, t.io, text);
    defer t.allocator.free(spans);
    const expected: []const struct { text: []const u8, scope: []const u8 } = &.{
        .{ .text = "示例", .scope = "comment" },
        .{ .text = "platformio", .scope = "type" },
        .{ .text = "env:uno", .scope = "label" },
        .{ .text = "platform =", .scope = "keyword" },
        .{ .text = "atmelavr", .scope = "string" },
        .{ .text = "monitor_speed", .scope = "property" },
        .{ .text = "115200", .scope = "number" },
        .{ .text = "https://example.test/lib", .scope = "string.escape" },
        .{ .text = "yes", .scope = "boolean" },
        .{ .text = "${common.flags}", .scope = "constant" },
    };
    for (expected) |token| {
        const offset = std.mem.indexOf(u8, text, token.text).?;
        const actual = for (spans) |span| {
            if (span.start <= offset and offset < span.end) break span.scope;
        } else return error.MissingHighlight;
        try t.expectEqualStrings(token.scope, actual);
    }
    var disabled = host.handle(&page, .en, .{ .disable = "platformio" }, null) orelse return error.PlatformIoDisableFailed;
    defer disabled.config.deinit();
    try t.expect(disabled.config.matchLanguage("platformio.ini") == null);
    var removed = host.handle(&page, .en, .{ .uninstall = "platformio" }, null) orelse return error.PlatformIoUninstallFailed;
    defer removed.config.deinit();
    try t.expect(removed.config.languages.match("platformio.ini") == null);
}

test "bundled Catppuccin Icons installs as icons and supplies distinct Zig and Rust SVGs" {
    const t = std.testing;
    const id = "catppuccin-icons";
    var cfg = t.tmpDir(.{});
    defer cfg.cleanup();
    var host: Host = .init(t.allocator, t.io, cfg.dir);
    defer host.deinit();
    for (bundled, &host.bundled_paths) |item, *path| {
        if (std.mem.eql(u8, item.row.id, id)) path.* = "examples/extensions/catppuccin-icons";
    }
    var page: page_mod.Page = .{};
    defer page.deinit();
    host.refresh(&page, .en);
    try t.expect(page.rows.len == 1 and page.rows[0].icon_themes and !page.rows[0].installed);

    var installed = host.handle(&page, .en, .{ .install = id }, null) orelse
        return error.IconCatalogInstallFailed;
    defer installed.config.deinit();
    try t.expect(page.rows[0].installed and page.rows[0].icon_themes and !page.rows[0].themes);
    try t.expectEqualStrings(id, installed.theme.?.id());
    try t.expect(!installed.theme.?.has_colors);
    try t.expectEqual(@as(usize, 8), installed.config.icon_catalog.len);
    const entry = installed.config.iconThemeNamed("Catppuccin Mocha") orelse
        return error.MissingIconTheme;
    const zig = settings.icons.fileIcon(&entry.theme, null, "build.zig") orelse
        return error.MissingZigIcon;
    const rust = settings.icons.fileIcon(&entry.theme, null, "main.rs") orelse
        return error.MissingRustIcon;
    const zig_svg = entry.pack.resource(zig.path) orelse return error.MissingZigSvg;
    const rust_svg = entry.pack.resource(rust.path) orelse return error.MissingRustSvg;
    try t.expect(!std.mem.eql(u8, zig_svg, rust_svg));

    var disabled = host.handle(&page, .en, .{ .disable = id }, null) orelse
        return error.IconDisableFailed;
    defer disabled.config.deinit();
    try t.expect(disabled.config.iconThemeNamed("Catppuccin Mocha") == null);
    try t.expect(page.rows[0].icon_themes and !page.rows[0].enabled);
}

test "bundled Keil manifest enables only its native task adapter" {
    const t = std.testing;
    const id = "keil-task-in-autocode";
    var cfg = t.tmpDir(.{});
    defer cfg.cleanup();
    var host: Host = .init(t.allocator, t.io, cfg.dir);
    defer host.deinit();
    for (bundled, &host.bundled_paths) |item, *path| {
        if (std.mem.eql(u8, item.row.id, id)) path.* = "examples/extensions/" ++ id;
    }
    var page: page_mod.Page = .{};
    defer page.deinit();
    host.refresh(&page, .en);
    var installed = host.handle(&page, .en, .{ .install = id }, null) orelse return error.KeilCatalogInstallFailed;
    defer installed.config.deinit();
    try t.expect(installed.config.keil_tasks and installed.theme == null);
    try t.expect(page.rows[0].embedded_tasks and !page.rows[0].language_servers);
    var disabled = host.handle(&page, .en, .{ .disable = id }, null) orelse return error.KeilDisableFailed;
    defer disabled.config.deinit();
    try t.expect(!disabled.config.keil_tasks and page.rows[0].embedded_tasks);
}
