//! Executes extension page requests between frames and keeps the page's row snapshot.
const std = @import("std");
const extensions = @import("autocode_extensions");
const settings = @import("autocode_settings");
const page_mod = @import("autocode_shell").extensions_page;
const Locale = @import("autocode_i18n").Locale;
const registry = extensions.registry;
const Allocator = std.mem.Allocator;
const bundled = @import("extension_catalog.zig").bundled;

pub const Host = struct {
    gpa: Allocator,
    io: std.Io,
    /// Borrowed Zig config directory; null disables management.
    config: ?std.Io.Dir,
    /// Absolute package paths owned by the caller's startup arena.
    bundled_paths: [bundled.len]?[]const u8 = @splat(null),
    /// Keeps the last rendered frame's row strings alive across refresh.
    previous: std.heap.ArenaAllocator,
    /// Owns `rows` and `notice`; replaced on every refresh.
    arena: std.heap.ArenaAllocator,

    pub fn init(gpa: Allocator, io: std.Io, config: ?std.Io.Dir) Host {
        return .{
            .gpa = gpa,
            .io = io,
            .config = config,
            .previous = .init(gpa),
            .arena = .init(gpa),
        };
    }

    pub fn deinit(self: *Host) void {
        self.previous.deinit();
        self.arena.deinit();
    }

    /// Discovers only catalog entries pinned by this release.
    pub fn discoverCatalog(self: *Host, arena: Allocator, exe_dir: std.Io.Dir) !void {
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try exe_dir.realPath(self.io, &buffer);
        for (bundled, &self.bundled_paths) |item, *path| {
            const relative = try std.fs.path.join(arena, &.{ "catalog", item.row.id });
            const info = exe_dir.statFile(self.io, relative, .{ .follow_symlinks = false }) catch |err|
                switch (err) {
                    error.FileNotFound => continue,
                    else => return err,
                };
            if (info.kind == .directory)
                path.* = try std.fs.path.join(arena, &.{ buffer[0..len], relative });
        }
    }

    /// Rebuilds the page rows from the published inventory.
    pub fn refresh(self: *Host, page: *page_mod.Page, locale: Locale) void {
        self.resetPage(page);
        const dir = self.config orelse return;
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        const items = registry.snapshot(scratch.allocator(), self.io, dir) catch |err| {
            page.notice = self.message(locale, .ext_list_failed, @errorName(err));
            return;
        };
        self.projectRows(page, locale, items);
    }

    /// Use the same verified inventory as the startup configuration. No I/O.
    pub fn projectStartup(self: *Host, page: *page_mod.Page, locale: Locale, config: *const settings.Config) void {
        self.resetPage(page);
        if (!page.unavailable) self.projectRows(page, locale, config.loaded_extensions);
    }

    fn resetPage(self: *Host, page: *page_mod.Page) void {
        std.mem.swap(std.heap.ArenaAllocator, &self.previous, &self.arena);
        _ = self.arena.reset(.retain_capacity);
        page.rows = &.{};
        page.notice = null;
        page.confirm = null;
        page.unavailable = self.config == null;
    }

    fn projectRows(self: *Host, page: *page_mod.Page, locale: Locale, items: []const registry.Installed) void {
        self.buildRows(items, page) catch |err| {
            page.notice = self.message(locale, .ext_list_failed, @errorName(err));
        };
    }

    fn buildRows(self: *Host, items: []const registry.Installed, page: *page_mod.Page) Allocator.Error!void {
        const arena = self.arena.allocator();
        var rows: std.ArrayList(page_mod.Row) = .empty;
        try rows.ensureTotalCapacity(arena, items.len + bundled.len);
        for (items) |item| rows.appendAssumeCapacity(try rowFor(arena, item));
        for (bundled, self.bundled_paths) |item, path| {
            if (path == null) continue;
            for (items) |installed| {
                if (std.mem.eql(u8, installed.entry.id, item.row.id)) break;
            } else rows.appendAssumeCapacity(item.row);
        }
        std.mem.sort(page_mod.Row, rows.items, {}, byName);
        page.rows = rows.items;
    }

    /// Runs `page.requested`, if any. `picked` is the folder chosen for an import, already
    /// owned by the caller; null cancels an import. The caller owns the committed config.
    pub fn handle(
        self: *Host,
        page: *page_mod.Page,
        locale: Locale,
        request: page_mod.Request,
        picked: ?[]const u8,
    ) ?struct { theme: ?registry.InstalledTheme, config: settings.Config } {
        const dir = self.config orelse return null;
        var theme: ?registry.InstalledTheme = null;
        const action: registry.Action = switch (request) {
            .import => .{ .install = .{ .path = picked orelse return null, .theme = &theme } },
            .install => |id| blk: {
                for (bundled, self.bundled_paths) |item, path| {
                    if (!std.mem.eql(u8, id, item.row.id)) continue;
                    break :blk .{ .install = .{
                        .path = path orelse return null,
                        .expected_digest = item.digest,
                        .theme = &theme,
                    } };
                }
                return null;
            },
            .enable => |id| .{ .enable = id },
            .disable => |id| .{ .disable = id },
            .uninstall => |id| .{ .uninstall = id },
            .reimport => |id| .{ .reinstall = id },
            .revoke_lsp => return null, // The workbench owns process grants and sessions.
        };
        // Ids borrow the old rows; the change finishes before refresh resets their arena.
        const result = settings.Config.changeExtensions(self.gpa, self.io, dir, action);
        self.refresh(page, locale);
        if (result) |config| return .{ .theme = theme, .config = config } else |err| {
            page.notice = switch (err) {
                error.PackageDigestMismatch => locale.text(.ext_catalog_integrity),
                error.Busy => locale.text(.ext_busy),
                else => self.message(locale, .ext_action_failed, @errorName(err)),
            };
            return null;
        }
    }

    fn rowFor(arena: Allocator, item: registry.Installed) Allocator.Error!page_mod.Row {
        const entry = item.entry;
        var row: page_mod.Row = .{
            .id = try arena.dupe(u8, entry.id),
            .name = try arena.dupe(u8, entry.name),
            .version = try arena.dupe(u8, entry.version),
            .enabled = entry.enabled,
            .dev = entry.dev,
            .failure = if (item.failure) |failure| try arena.dupe(u8, failure) else null,
            .themes = false,
        };
        if (item.pack) |pack| {
            row.themes = pack.theme_count != 0;
            row.icon_themes = pack.icon_theme_count != 0;
            row.languages = pack.languages.len != 0;
            row.language_servers = pack.manifest.language_servers.len != 0;
            row.embedded_tasks = pack.manifest.keil_tasks;
            if (pack.manifest.description) |description| row.description = try arena.dupe(u8, description);
            row.authors = try authorNames(arena, pack.manifest.authors);
        } else {
            for (entry.provides) |kind| {
                row.themes = row.themes or std.mem.eql(u8, kind, "themes");
                row.icon_themes = row.icon_themes or std.mem.eql(u8, kind, "icon_themes");
                row.languages = row.languages or std.mem.eql(u8, kind, "languages");
                row.language_servers = row.language_servers or std.mem.eql(u8, kind, "language_servers");
                row.embedded_tasks = row.embedded_tasks or std.mem.eql(u8, kind, "embedded_tasks");
            }
        }
        return row;
    }

    fn message(self: *Host, locale: Locale, prefix: @import("autocode_i18n").Message, detail: []const u8) []const u8 {
        return std.mem.concat(self.arena.allocator(), u8, &.{ locale.text(prefix), detail }) catch
            locale.text(prefix);
    }
};

fn authorNames(arena: Allocator, authors: []const []const u8) Allocator.Error![]const u8 {
    var names: std.ArrayList(u8) = .empty;
    for (authors) |author| {
        const name = std.mem.trim(u8, author[0 .. std.mem.indexOfScalar(u8, author, '<') orelse author.len], " \t");
        if (name.len == 0 or std.mem.indexOfScalar(u8, name, '@') != null) continue;
        if (names.items.len != 0) try names.appendSlice(arena, ", ");
        try names.appendSlice(arena, name);
    }
    return names.items;
}

fn byName(_: void, a: page_mod.Row, b: page_mod.Row) bool {
    return std.ascii.lessThanIgnoreCase(a.name, b.name);
}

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

test "query assets control highlight scopes without host changes and a bad update preserves the live version" {
    const t = std.testing;
    const io = t.io;
    const gpa = t.allocator;
    var config = t.tmpDir(.{});
    defer config.cleanup();
    var package = t.tmpDir(.{});
    defer package.cleanup();
    const original = "examples/extensions/zig";
    const text = "fn foo() void {}\nfn bar() void { foo(); }";
    const original_action: registry.Action = .{ .install = .{ .path = original } };
    var upstream = try settings.Config.changeExtensions(gpa, io, config.dir, original_action);
    defer upstream.deinit();
    try expectScope(&upstream, text, @intCast(std.mem.indexOf(u8, text, "foo").?), "function.definition");
    try expectScope(&upstream, text, @intCast(std.mem.lastIndexOf(u8, text, "foo").?), "function.call");

    try package.dir.createDirPath(io, "languages/custom");
    const manifest = "id = \"custom\"\nname = \"Custom\"\nversion = \"1\"\nschema_version = 1\n" ++
        "languages = [\"languages/custom/config.toml\"]\n";
    try package.dir.writeFile(io, .{ .sub_path = "extension.toml", .data = manifest });
    try package.dir.writeFile(io, .{ .sub_path = "LICENSE", .data = "Test package license\n" });
    try package.dir.writeFile(io, .{ .sub_path = "languages/custom/config.toml", .data = "name = \"Custom\"\ngrammar = \"zig\"\npath_suffixes = [\"custom.zig\"]\n" });
    const custom_query = "languages/custom/highlights.scm";
    const good = "(function_declaration name: (identifier) @type)\n";
    try package.dir.writeFile(io, .{ .sub_path = custom_query, .data = good });
    var absolute: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = absolute[0..try package.dir.realPath(io, &absolute)];
    var active = try settings.Config.changeExtensions(gpa, io, config.dir, .{ .install = .{ .path = path } });
    defer active.deinit();
    try expectScope(&active, text, 3, "type");

    const index_path = "extensions/index.json";
    const before = try config.dir.readFileAlloc(io, index_path, gpa, .limited(64 * 1024));
    defer gpa.free(before);
    // Valid S-expression, but its node does not exist in the registered grammar.
    try package.dir.writeFile(io, .{ .sub_path = custom_query, .data = "(unknown_node) @type\n" });
    if (settings.Config.changeExtensions(gpa, io, config.dir, .{ .install = .{
        .path = path,
        .replace = true,
    } })) |snapshot| {
        var rejected = snapshot;
        rejected.deinit();
        return error.InvalidQueryWasInstalled;
    } else |err| try t.expectEqual(error.QueryNodeType, err);
    const after = try config.dir.readFileAlloc(io, index_path, gpa, .limited(64 * 1024));
    defer gpa.free(after);
    try t.expectEqualStrings(before, after);
    const installed_path = "extensions/installed/custom/" ++ custom_query;
    const copy = try config.dir.readFileAlloc(io, installed_path, gpa, .limited(4096));
    defer gpa.free(copy);
    try t.expectEqualStrings(good, copy);
    try expectScope(&active, text, 3, "type");

    var disabled = try settings.Config.changeExtensions(gpa, io, config.dir, .{ .disable = "custom" });
    defer disabled.deinit();
    try expectScope(&disabled, text, 3, "function.definition");
}

fn expectScope(config: *const settings.Config, text: []const u8, offset: u32, scope: []const u8) !void {
    const t = std.testing;
    const entry = config.languages.match("src/test.custom.zig") orelse return error.NoLanguage;
    const query = entry.query orelse return error.NoQuery;
    const spans = try query.highlight(t.allocator, t.io, text);
    defer t.allocator.free(spans);
    for (spans) |span| {
        if (span.start <= offset and offset < span.end) return t.expectEqualStrings(scope, span.scope);
    }
    return error.NoCapture;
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

test {
    _ = @import("extension_language_test.zig");
}
