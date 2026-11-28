//! Native Windows entry for the Autocode workspace.
const std = @import("std");
const ui = @import("zigui_ui");
const base = @import("zigui_base");
const shell = @import("autocode_shell");
const settings = @import("autocode_settings");
const Locale = @import("autocode_i18n").Locale;
const appearance = @import("platform/windows/appearance.zig");
const Workbench = @import("workbench.zig").Workbench;
const project = @import("autocode_project");
const ExtensionHost = @import("extension_host.zig").Host;
const file_icons = @import("icon_provider.zig");
const icon_smoke = @import("icon_smoke.zig");
const runtime_dirs = @import("runtime_dirs.zig");

test {
    _ = @import("workspace_locations.zig");
    _ = @import("recent_projects.zig");
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const options = try Options.parse(args);
    const smoke = options.smoke or options.capture != null;
    const io = init.io;
    const exe_dir = try runtime_dirs.openExeDir(io);
    defer exe_dir.close(io);
    const logs = try runtime_dirs.openChild(io, exe_dir, "logs");
    defer logs.close(io);
    var sink = try base.FileSink.open(io, logs, "autocode.log", base.FileSink.default_max_bytes);
    defer sink.deinit();
    const log = base.Logger.init(sink.sink(), base.log.ioClock(&io), .info);
    const config_dir = try runtime_dirs.openConfig(io, exe_dir, options.config_dir);
    defer config_dir.close(io);
    const History = @import("recent_projects.zig").History;
    var recent: ?History = if (smoke) null else History.load(init.gpa, io, config_dir) catch blk: {
        log.warn("app.projects.recent_load_failed", .{ .code = base.Code.storage });
        break :blk null;
    };
    defer if (recent) |*history| history.deinit(init.gpa);
    var config = try settings.Config.load(init.gpa, io, config_dir);
    defer config.deinit();
    const system = Workbench.systemAppearance();
    const prefs = config.projectUi(system);
    var text = try ui.platform.DirectWriteText.init(init.gpa, .{ .log = log });
    defer text.deinit();
    var chat = shell.Conversation.init(init.gpa);
    defer chat.deinit();
    if (options.replay) |path| loadReplay(&chat, init.gpa, io, path) catch |err| {
        if (smoke) return err;
        chat.showReplayFailure();
        log.warn("app.replay.import_failed", .{});
    };
    var terminal = shell.TerminalPane.init(init.gpa);
    defer terminal.deinit();
    var window: ui.platform.Window = undefined;
    var app: Workbench = .{
        .allocator = init.gpa,
        .config = &config,
        .window = &window,
        .log = log,
        .io = io,
        .recent = if (recent) |*history| .{ .history = history, .dir = config_dir } else null,
        .language = .{ .runtime = if (smoke) null else .{
            .env = init.environ_map,
            .config = config_dir,
            .exe = exe_dir,
        } },
        .shell = .{
            .locale = options.locale orelse appearance.displayLocale(),
            .recent_projects = if (recent) |*history| history.items() else &.{},
        },
    };
    app.shell.showConversationWorkspace(&chat, &terminal);
    var extension_host = ExtensionHost.init(init.gpa, io, config_dir);
    defer extension_host.deinit();
    extension_host.discoverCatalog(init.arena.allocator(), exe_dir) catch {
        log.warn("app.extensions.catalog_unavailable", .{ .code = base.Code.storage });
    };
    app.extensions = &extension_host;
    extension_host.refresh(&app.shell.extensions, app.shell.locale);
    app.shell.settings_menu.bindings = config.keymap();
    const startup_theme = config.configuredThemeName(system);
    app.shell.theme_picker.catalog = config.themeCatalog();
    app.shell.theme_picker.configured_name = startup_theme;
    app.shell.theme_picker.persist = !smoke or options.smoke_theme != null;
    app.applied_theme_name = startup_theme;
    app.shell.workspace.font_size = prefs.buffer_font_size;
    app.shell.workspace.syntax = prefs.syntax;
    var svg_cache = ui.SvgCache.init(init.gpa);
    defer svg_cache.deinit();
    var icon_provider: file_icons.Provider = .{};
    icon_provider.defaults = file_icons.loadDefaults(init.arena.allocator(), io, exe_dir) catch blk: {
        log.warn("app.icons.defaults_unavailable", .{ .code = base.Code.storage });
        break :blk &.{};
    };
    app.shell.workspace.icons.cache = &svg_cache;
    app.shell.activity_icons = &svg_cache;
    app.icons = &icon_provider;
    app.shell.icon_picker.catalog = config.icon_catalog;
    app.shell.icon_picker.persist = !smoke or options.smoke_theme != null;
    app.shell.preferences.icon_themes = config.icon_catalog;
    _ = file_icons.sync(&app);
    try window.init(init.gpa, text.system(), ui.View.init(&app.shell, shell.Shell.view), .{
        .title = "Autocode",
        .size = if (options.capture != null)
            .{ .w = 1531, .h = 1000 }
        else
            .{ .w = 1280, .h = 840 },
        .theme = prefs.theme,
        .frameless = true,
        .visible = !smoke,
        .gpu = if (smoke) null else .auto,
        .io = io,
        .log = log,
        .frame_hooks = .{
            .ptr = &app,
            .before = Workbench.beforeFrame,
            .after = Workbench.afterFrame,
            .settings_changed = Workbench.settingsChanged,
        },
    });
    defer window.deinit();
    defer app.deinit();
    if (options.smoke_theme) |action| {
        window.frame();
        app.shell.dispatchCommand(&window.ctx, .open_extensions);
        window.frame();
        const original = window.ctx.theme;
        const original_icons = try init.arena.allocator().dupe(u8, app.shell.icon_picker.confirmedName());
        switch (action) {
            .import => |path| app.changeExtension(.import, path),
            .install => |id| {
                var available = false;
                for (app.shell.extensions.rows) |row| {
                    if (!row.installed and std.mem.eql(u8, row.id, id)) available = true;
                }
                if (!available) return error.CatalogItemMissing;
                app.shell.extensions.requested = .{ .install = id };
                window.frame();
                for (app.shell.extensions.rows) |row| {
                    if (std.mem.eql(u8, row.id, id) and !row.installed)
                        return error.CatalogInstallFailed;
                }
            },
        }
        if (!std.meta.eql(window.ctx.theme, original)) return error.ThemeAppliedWithoutConfirmation;
        window.frame();
        if (app.shell.icon_picker.package_filter != null) {
            if (!std.mem.eql(u8, app.shell.icon_picker.confirmedName(), original_icons) or
                !std.mem.eql(u8, app.shell.icon_picker.effectiveName(), original_icons))
                return error.IconsAppliedWithoutConfirmation;
            return icon_smoke.run(&app);
        }
        const id = app.shell.theme_picker.package_filter orelse return error.ThemePickerMissing;
        return smokePack(&app, id);
    }
    if (options.theme_pack) |id| {
        try openPackPicker(&app, id);
        if (options.smoke) return smokePack(&app, id);
        if (options.capture_view == .theme and options.capture != null) {
            return captureFrame(init, &window, options.capture.?);
        }
    }
    if (!smoke) if (options.workspace) |path| app.open(path);
    // A capture shows the real tree without starting the watcher thread.
    var capture_tree: ?project.Snapshot = null;
    defer if (capture_tree) |*s| s.deinit();
    if (options.capture != null) if (options.workspace) |path| {
        app.shell.project_name = std.Io.Dir.path.basename(path);
        var model = try project.Model.init(init.gpa, io, path, .{});
        defer model.deinit();
        capture_tree = try model.scan(.{});
        app.shell.workspace.status = .ready;
        app.shell.workspace.setEntries(capture_tree.?.items());
        app.shell.showProjectSidebar();
    };
    window.frame();
    if (smoke) {
        if (window.pixmap == null) return error.WorkbenchFrameMissing;
        if (window.ctx.regions.items.len != 1) return error.WorkbenchFrameMissing;
        var vertical = false;
        var horizontal = false;
        for (window.ctx.hits.items) |hit| {
            vertical = vertical or hit.cursor == .resize_ew;
            horizontal = horizontal or hit.cursor == .resize_ns;
        }
        if (!vertical or !horizontal) return error.WorkbenchSplitterMissing;
        // Exercise the release view without opening a user window or starting a terminal.
        window.ctx.input.pushKey(.{ .key = .f10 });
        window.frame();
        if (!app.shell.menu.open or window.ctx.focus == 0) return error.WorkbenchMenuMissing;
        if (options.capture_view == .file_menu) {
            window.ctx.input.pushKey(.{ .key = .right });
            window.frame();
        }
        if (options.capture != null and options.capture_view == .workbench) {
            window.ctx.input.pushKey(.{ .key = .escape });
            window.frame();
            if (app.shell.menu.open) return error.WorkbenchMenuStillOpen;
        }
        if (options.capture_view == .theme or options.capture == null) {
            for (0..2) |_| {
                window.ctx.input.pushKey(.{ .key = .down });
                window.frame();
            }
            window.ctx.input.pushKey(.{ .key = .enter });
            window.frame();
            if (app.shell.menu.open or !app.shell.theme_picker.open) {
                return error.ThemePickerMissing;
            }
            if (options.capture == null) {
                window.ctx.input.pushText(settings.light_theme_name);
                window.frame();
                const light = config.projectNamedTheme(settings.light_theme_name).?;
                if (!app.shell.theme_picker.open or
                    !std.meta.eql(window.ctx.theme, light.theme)) return error.ThemePreviewFailed;
                window.ctx.input.pushKey(.{ .key = .escape });
                window.frame();
                if (app.shell.theme_picker.open or
                    !std.meta.eql(window.ctx.theme, prefs.theme)) return error.ThemeRevertFailed;
                window.ctx.input.pushKey(.{ .key = .f10 });
                window.frame();
                for (0..2) |_| {
                    window.ctx.input.pushKey(.{ .key = .down });
                    window.frame();
                }
                window.ctx.input.pushKey(.{ .key = .enter });
                window.frame();
                window.ctx.input.pushText(settings.light_theme_name);
                window.frame();
                window.ctx.input.pushKey(.{ .key = .enter });
                window.frame();
                if (app.shell.theme_picker.open or app.shell.theme_picker.choice != .named or
                    !std.mem.eql(u8, app.shell.theme_picker.choice.named, settings.light_theme_name) or
                    !std.meta.eql(window.ctx.theme, light.theme)) return error.ThemeSwitchFailed;
            }
        }
        if (options.capture_view == .keymap) {
            window.ctx.input.pushKey(.{ .key = .down });
            window.frame();
            window.ctx.input.pushKey(.{ .key = .enter });
            window.frame();
            if (app.shell.menu.open or !app.shell.settings_menu.keymap_open) {
                return error.KeymapViewerMissing;
            }
        }
        if (options.capture == null or options.capture_view == .settings) {
            if (options.capture == null) {
                window.ctx.input.pushKey(.{ .key = .f10 });
                window.frame();
            }
            window.ctx.input.pushKey(.{ .key = .enter });
            window.frame();
            if (app.shell.menu.open or !app.shell.preferences.open) return error.SettingsMissing;
            if (options.capture != null) {
                window.ctx.input.pushKey(.{ .key = .enter });
                window.frame();
                window.frame();
            }
            if (options.capture == null) {
                // Focus starts at the theme dropdown; the next one holds the density choices.
                const gap = window.ctx.theme.controls.gap;
                for ([_]ui.input.Key{ .tab, .enter, .down, .enter }) |key| {
                    window.ctx.input.pushKey(.{ .key = key });
                    window.frame();
                }
                if (app.shell.preferences.density != .compact or
                    window.ctx.theme.controls.gap >= gap) return error.DensitySwitchFailed;
                const before = app.shell.locale;
                const desired: Locale = if (before == .en) .zh_cn else .en;
                // The file icon dropdown sits between density and language.
                for ([_]ui.input.Key{ .tab, .tab, .enter, .down, .enter }) |key| {
                    window.ctx.input.pushKey(.{ .key = key });
                    window.frame();
                }
                if (app.shell.locale != desired or !app.shell.preferences.open) {
                    return error.LocaleSwitchFailed;
                }
            }
        }
        if (options.capture == null or options.capture_view == .extensions) {
            // Reaches the page through the app menu, then exercises filtering without I/O.
            app.shell.preferences.open = false;
            app.shell.menu.open = false;
            window.frame();
            app.shell.dispatchCommand(&window.ctx, .open_extensions);
            window.frame();
            if (!app.shell.extensions_open or app.shell.active_tab != .extensions)
                return error.ExtensionsPageMissing;
            if (options.capture == null) {
                app.shell.extensions.status = .not_installed;
                window.frame();
                app.shell.extensions.status = .all;
                window.frame();
            }
        }
        if (options.capture) |path| {
            try captureFrame(init, &window, path);
        }
        return;
    }
    log.info("app.workbench.started", .{});
    window.run();
    log.info("app.workbench.closed", .{});
}

fn openPackPicker(app: *Workbench, id: []const u8) error{ThemePackUnavailable}!void {
    if (!app.shell.theme_picker.openPackage(id)) return error.ThemePackUnavailable;
    app.window.frame();
}

fn smokePack(app: *Workbench, id: []const u8) !void {
    const picker = &app.shell.theme_picker;
    const window = app.window;
    const original = window.ctx.theme;
    const original_syntax = app.shell.workspace.syntax;
    const choice = picker.choice;
    const config_dir = app.extensions.?.config.?;
    const before = if (picker.persist) try icon_smoke.readSettings(app, config_dir) else null;
    defer if (before) |bytes| app.allocator.free(bytes);
    if (!picker.open or window.ctx.focus == 0) return error.ThemePickerMissing;
    window.ctx.input.pushKey(.{ .key = .down });
    window.frame();
    const preview = picker.preview orelse return error.ThemePreviewFailed;
    const expected = app.config.projectNamedTheme(preview) orelse return error.ThemePreviewFailed;
    if (!std.meta.eql(window.ctx.theme, expected.theme) or
        !app.shell.workspace.syntax.eql(expected.syntax) or
        !std.meta.eql(picker.choice, choice))
    {
        return error.ThemePreviewFailed;
    }
    window.ctx.input.pushKey(.{ .key = .escape });
    window.frame();
    if (picker.open or !std.meta.eql(window.ctx.theme, original) or
        !app.shell.workspace.syntax.eql(original_syntax)) return error.ThemeRevertFailed;
    if (picker.persist) {
        const after = try icon_smoke.readSettings(app, config_dir);
        defer if (after) |bytes| app.allocator.free(bytes);
        if ((before == null) != (after == null) or
            !std.mem.eql(u8, before orelse "", after orelse "")) return error.ThemeCancelWroteSettings;
    }

    try openPackPicker(app, id);
    window.ctx.input.pushKey(.{ .key = .down });
    window.frame();
    window.ctx.input.pushKey(.{ .key = .enter });
    window.frame();
    const confirmed = app.config.projectNamedTheme(picker.confirmedName()) orelse
        return error.ThemeSwitchFailed;
    // A successful persistent confirmation can retire the old catalog containing `preview`.
    if (picker.open or !std.meta.eql(window.ctx.theme, expected.theme) or
        !app.shell.workspace.syntax.eql(confirmed.syntax)) return error.ThemeSwitchFailed;
    if (picker.persist) {
        var reloaded = try settings.Config.load(app.allocator, app.io, config_dir);
        defer reloaded.deinit();
        const system = Workbench.systemAppearance();
        const persisted = reloaded.projectUi(system);
        if (!std.mem.eql(u8, picker.confirmedName(), reloaded.configuredThemeName(system)) or
            !std.meta.eql(expected.theme, persisted.theme) or
            !app.shell.workspace.syntax.eql(persisted.syntax) or
            persisted.buffer_font_size != expected.buffer_font_size) return error.ThemeNotPersisted;
    } else if (picker.choice != .named or !std.mem.eql(u8, picker.choice.named, preview)) {
        return error.ThemeSwitchFailed;
    }
}

fn captureFrame(init: std.process.Init, window: *ui.platform.Window, path: []const u8) !void {
    const pixmap = window.pixmap orelse return error.WorkbenchFrameMissing;
    const bytes = try ui.png.encode(init.gpa, pixmap);
    defer init.gpa.free(bytes);
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = path, .data = bytes });
}

fn loadReplay(chat: *shell.Conversation, gpa: std.mem.Allocator, io: std.Io, path: []const u8) !void {
    const dir = std.Io.Dir.cwd();
    const before = try dir.statFile(io, path, .{ .follow_symlinks = false });
    if (before.kind != .file) return error.NotRegularFile;
    if (before.size > shell.Conversation.max_replay_bytes) return error.LimitExceeded;
    const file = try dir.openFile(io, path, .{ .allow_directory = false, .follow_symlinks = false });
    defer file.close(io);
    if ((try file.stat(io)).kind != .file) return error.NotRegularFile;
    var buffer: [4096]u8 = undefined;
    var reader = file.reader(io, &buffer);
    const limit = std.Io.Limit.limited(shell.Conversation.max_replay_bytes);
    const bytes = try reader.interface.allocRemaining(gpa, limit);
    defer gpa.free(bytes);
    try chat.importCodex(bytes);
}

const Options = struct {
    smoke: bool = false,
    config_dir: ?[]const u8 = null,
    workspace: ?[]const u8 = null,
    locale: ?Locale = null,
    capture: ?[]const u8 = null,
    capture_view: enum { workbench, menu, file_menu, theme, keymap, settings, extensions } = .workbench,
    replay: ?[]const u8 = null,
    theme_pack: ?[]const u8 = null,
    smoke_theme: ?union(enum) { import: []const u8, install: []const u8 } = null,

    fn parse(args: []const [:0]const u8) error{InvalidArgument}!Options {
        var result: Options = .{};
        var i: usize = 1;
        while (i < args.len) : (i += 1) {
            if (std.mem.eql(u8, args[i], "--hidden-smoke") and !result.smoke) {
                result.smoke = true;
            } else if ((std.mem.eql(u8, args[i], "--capture-workbench") or
                std.mem.eql(u8, args[i], "--capture-menu") or
                std.mem.eql(u8, args[i], "--capture-file-menu") or
                std.mem.eql(u8, args[i], "--capture-theme") or
                std.mem.eql(u8, args[i], "--capture-keymap") or
                std.mem.eql(u8, args[i], "--capture-settings") or
                std.mem.eql(u8, args[i], "--capture-extensions")) and result.capture == null and
                i + 1 < args.len and args[i + 1].len != 0)
            {
                result.capture_view = if (std.mem.eql(u8, args[i], "--capture-menu"))
                    .menu
                else if (std.mem.eql(u8, args[i], "--capture-file-menu"))
                    .file_menu
                else if (std.mem.eql(u8, args[i], "--capture-theme"))
                    .theme
                else if (std.mem.eql(u8, args[i], "--capture-keymap"))
                    .keymap
                else if (std.mem.eql(u8, args[i], "--capture-settings"))
                    .settings
                else if (std.mem.eql(u8, args[i], "--capture-extensions"))
                    .extensions
                else
                    .workbench;
                i += 1;
                result.capture = args[i];
            } else if (std.mem.eql(u8, args[i], "--config-dir") and result.config_dir == null and
                i + 1 < args.len and args[i + 1].len != 0)
            {
                i += 1;
                result.config_dir = args[i];
            } else if (std.mem.eql(u8, args[i], "--theme-pack") and result.theme_pack == null and
                i + 1 < args.len and args[i + 1].len != 0)
            {
                i += 1;
                result.theme_pack = args[i];
            } else if ((std.mem.eql(u8, args[i], "--smoke-import-theme") or
                std.mem.eql(u8, args[i], "--smoke-install-theme")) and
                result.smoke_theme == null and i + 1 < args.len and args[i + 1].len != 0)
            {
                const install = std.mem.eql(u8, args[i], "--smoke-install-theme");
                i += 1;
                result.smoke_theme = if (install) .{ .install = args[i] } else .{ .import = args[i] };
            } else if (std.mem.eql(u8, args[i], "--workspace") and result.workspace == null and
                i + 1 < args.len and std.Io.Dir.path.isAbsolute(args[i + 1]))
            {
                i += 1;
                result.workspace = args[i];
            } else if (std.mem.eql(u8, args[i], "--replay-codex") and result.replay == null and
                i + 1 < args.len and args[i + 1].len != 0)
            {
                i += 1;
                result.replay = args[i];
            } else if (std.mem.eql(u8, args[i], "--locale") and result.locale == null and
                i + 1 < args.len)
            {
                i += 1;
                result.locale = Locale.parse(args[i]) orelse return error.InvalidArgument;
            } else return error.InvalidArgument;
        }
        if (result.smoke_theme != null and (!result.smoke or result.config_dir == null or
            result.theme_pack != null or result.capture != null)) return error.InvalidArgument;
        if (result.theme_pack != null and result.capture != null and
            result.capture_view != .theme) return error.InvalidArgument;
        return result;
    }
};
