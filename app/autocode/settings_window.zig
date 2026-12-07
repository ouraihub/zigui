//! Settings window lifecycle, placement policy, and workbench settings synchronization.
const base = @import("zigui_base");
const std = @import("std");
const ui = @import("zigui_ui");
const settings = @import("autocode_settings");
const appearance = @import("platform/windows/appearance.zig");
const file_icons = @import("icon_provider.zig");
const partners = @import("coding_partners_host.zig");
const Workbench = @import("workbench.zig").Workbench;
const trust = @import("workspace_trust.zig");

/// Reads the operating system appearance.
pub fn systemAppearance() settings.Appearance {
    return if (appearance.prefersDark()) .dark else .light;
}

const Locale = @import("autocode_i18n").Locale;

pub const LogMemorySink = @import("log_viewer_memory.zig").Sink;

/// Borrows the startup logs directory and memory mirror until the workbench is deinitialized.
pub fn installLogViewer(self: *Workbench, folder: ?std.Io.Dir, memory: *LogMemorySink) void {
    self.shell.preferences.logs.source = .{
        .io = self.io,
        .folder = folder,
        .memory = memory,
        .recent = LogMemorySink.recent,
        .local_seconds = @import("platform/windows/log_viewer_time.zig").localSeconds,
    };
}

pub fn displayLocale(config: *const settings.Config, override: ?Locale) Locale {
    return override orelse if (config.appearance.language) |lang| switch (lang) {
        .en => .en,
        .zh_cn => .zh_cn,
    } else appearance.displayLocale();
}

pub fn projectAppearance(self: *Workbench, buffer_size: f32) void {
    const a = self.config.appearance;
    self.shell.locale = displayLocale(self.config, self.locale_override);
    const page = &self.shell.preferences;
    page.appearance_settings = a;
    page.appearance_theme = self.config.theme_model.describe();
    page.appearance_icons = self.config.icon_theme_setting.describe();
    page.appearance_themes = self.config.themeCatalog();
    page.editor_settings = self.config.editor;
    page.editor_languages = self.config.editor_languages;
    page.editor_language_servers = self.config.editor_language_servers;
    if (page.editor_language) |name| {
        page.editor_language = for (page.editor_languages) |item| {
            if (std.mem.eql(u8, item, name)) break item;
        } else null;
    }
    const space = &self.shell.workspace;
    space.editor_appearance = a.editor;
    const previous = &space.editor_settings;
    const next = &self.config.editor;
    if (previous.number(.project_panel_default_width, null) != next.number(.project_panel_default_width, null))
        self.shell.left.panel.extent = next.number(.project_panel_default_width, null);
    inline for (.{ .search, .outline, .git }, .{ .search_panel_default_width, .outline_panel_default_width, .git_panel_default_width }) |panel, id| {
        if (previous.number(id, null) != next.number(id, null)) self.shell.panels.widths.set(panel, null);
    }
    if (previous.flag(.terminal_flexible, null) != next.flag(.terminal_flexible, null))
        self.shell.terminal_extents = .initFill(null);
    space.editor_settings = self.config.editor;
    space.system_auto_hide_scrollbars = @import("platform/windows/appearance.zig").autoHideScrollbars();
    var buffer_face = a.buffer;
    buffer_face.size = buffer_size;
    space.buffer_typeface = buffer_face;
    var prose = a.ui;
    prose.size = a.markdown_size orelse buffer_size;
    prose.font.family = a.markdown_family orelse a.ui.font.family;
    prose.font.fallbacks = a.markdown_font_fallbacks orelse a.ui.font.fallbacks;
    space.markdown_typeface = prose;
    space.markdown_code_font = a.buffer.font;
    space.markdown_code_font.family = a.markdown_code_family orelse a.buffer.font.family;
}

/// Projects the current preferences into both windows.
pub fn settingsChanged(ptr: *anyopaque) void {
    const self: *Workbench = @ptrCast(@alignCast(ptr));
    const system = systemAppearance();
    const picker = &self.shell.theme_picker;
    picker.configured_name = self.config.configuredThemeName(system);
    const name = picker.effectiveName();
    const prefs = self.config.projectNamedTheme(name) orelse self.config.projectUi(system);
    self.applied_theme_name = name;
    const theme = prefs.theme;
    self.window.ctx.theme = theme;
    if (self.settings_window) |window| {
        window.ctx.theme = settingsWindowTheme(theme, name);
        if (!window.closed) window.waker().wake();
    }
    const buffer_size = self.buffer_zoom orelse prefs.buffer_font_size;
    self.shell.workspace.font_size = buffer_size;
    self.shell.workspace.syntax = prefs.syntax;
    const locale_before = self.shell.locale;
    projectAppearance(self, buffer_size);
    if (locale_before != self.shell.locale) {
        if (self.extensions) |host| host.refresh(&self.shell.extensions, self.shell.locale);
    }
    projectTerminal(self, buffer_size);
    projectGeneral(self);
    trust.settingsChanged(self);
    @import("agent_chat_host.zig").project(self);
    _ = file_icons.sync(self);
}

/// Rust `adjust_buffer_font_size` / `reset_buffer_font_size`: a session override of the
/// configured size, clamped to 6–100 px and never written to settings.json. The app has no
/// separate UI-font zoom, so Reset All Zoom clears the same override.
fn applyZoom(self: *Workbench, step: @import("autocode_shell").SettingsZoom) void {
    const current = self.buffer_zoom orelse self.config.appearance.buffer.size;
    self.buffer_zoom = switch (step) {
        .in => std.math.clamp(current + 1, 6, 100),
        .out => std.math.clamp(current - 1, 6, 100),
        .reset, .reset_all => null,
    };
}

pub fn projectGeneral(self: *Workbench) void {
    self.shell.general = self.config.general;
    const page = &self.shell.preferences;
    page.general_settings = self.config.general;
    page.general_profiles = self.config.profiles.names;
    page.general_profile = self.config.profiles.active;
    const viewer = &page.logs;
    if (viewer.visible != self.config.general.log_visible) self.log_refresh_at = null;
    viewer.visible = self.config.general.log_visible;
    viewer.level = self.config.general.log_level;
    viewer.level_pinned = self.log_level_pinned;
    if (!viewer.level_pinned) if (self.log_level_runtime) |threshold| {
        const level: base.log.Level = if (viewer.level == .debug) .debug else .info;
        threshold.store(@backingInt(level), .monotonic);
    };
}

/// Rebinds terminal preferences after startup or configuration replacement.
pub fn projectTerminal(self: *Workbench, buffer_font_size: f32) void {
    const page = &self.shell.preferences;
    page.terminal_settings = self.config.terminal;
    page.terminal_buffer_font_size = buffer_font_size;
    page.terminal_font = .{
        .family = self.config.terminal.font_family orelse self.config.buffer_font_family,
        .fallbacks = self.config.terminal.font_fallbacks orelse self.config.buffer_font_fallbacks,
        .features = self.config.terminal.font_features,
    };
    var prefs = self.config.terminal;
    prefs.font_size = prefs.font_size orelse buffer_font_size;
    self.shell.setTerminalPreferences(prefs);
    for (self.terminals.processes) |item| if (item) |terminal| terminal.setPrefs(prefs);
    if (self.shell.terminal) |pane| {
        pane.system_auto_hide_scrollbars = @import("platform/windows/appearance.zig").autoHideScrollbars();
        pane.font = page.terminal_font;
    }
}

/// Creates or activates the settings window; only newly visible windows are positioned.
pub fn open(self: *Workbench, visible: bool, size: ?ui.Size) !void {
    const page = &self.shell.preferences;
    if (self.settings_window) |window| {
        if (!window.closed) {
            if (page.focus_content) window.activate();
            window.waker().wake();
            return;
        }
        close(self);
        page.open = true;
    }
    const window = try self.allocator.create(ui.platform.Window);
    errdefer self.allocator.destroy(window);
    page.detached = true;
    page.native_caption = !self.window.frameless;
    errdefer page.detached = false;
    try window.init(self.allocator, self.window.ctx.text, ui.View.init(self, drawSettingsWindow), .{
        .title = "Autocode — Settings",
        .size = size orelse .{ .w = 900, .h = 743 },
        .visible = visible,
        .frameless = !page.native_caption,
        .owner = self.window,
        .center_on_owner = visible, // Offscreen captures keep their requested dimensions.
        .gpu = if (visible) .auto else null,
        .theme = settingsWindowTheme(self.window.ctx.theme, self.applied_theme_name orelse ""),
        .io = self.io,
        .log = self.log,
    });
    self.settings_window = window;
    window.frame_hooks = .{
        .ptr = self,
        .before = settingsBeforeFrame,
        .after = settingsAfterFrame,
        .before_destroy = settingsDestroyed,
    };
    window.frame();
    self.window.waker().wake();
}

fn settingsWindowTheme(theme: ui.Theme, name: []const u8) ui.Theme {
    if (!std.mem.eql(u8, name, settings.light_theme_name)) return theme;
    var result = theme;
    // Rust SettingsWindow uses the original light palette, not the workbench chrome overrides.
    result.title_background = .hex(0xdcdcdd);
    result.panel_background = .hex(0xebebec);
    result.content_background = .hex(0xfafafa);
    return result;
}

/// Destroys and releases the settings window, if present.
pub fn close(self: *Workbench) void {
    const window = self.settings_window orelse return;
    window.deinit();
    self.allocator.destroy(window);
    self.settings_window = null;
}

fn settingsDestroyed(ptr: *anyopaque) void {
    const self: *Workbench = @ptrCast(@alignCast(ptr));
    if (self.model_services) |host| host.stop();
    const page = &self.shell.preferences;
    partners.dismissRemoval(self);
    page.open = false;
    self.log_refresh_at = null;
    page.logs.requested = null;
    page.logs.refresh_requested = false;
    page.logs.open_requested = false;
    page.terminal_font_picker.open = false;
    page.appearance_font_picker.open = false;
    page.appearance_font_picker.deinit();
    page.cancelTerminalNumber();
    page.pending_section = null;
    page.detached = false;
    if (self.shell.security.prompt.kind == .blanket) self.shell.security.prompt.cancel();
    if (page.services) |*service| service.hide();
    if (page.services) |*service| service.busy = false;
    if (!self.window.closed) self.window.waker().wake();
}

fn drawSettingsWindow(self: *Workbench, c: *ui.Context) void {
    self.shell.preferences.drawWindow(
        c,
        self.shell.locale,
        self.shell.theme_picker.choice,
        self.shell.theme_picker.confirmedName(),
    );
    if (self.shell.security.prompt.kind == .blanket) self.shell.security.prompt.draw(c, self.shell.locale);
}

fn settingsBeforeFrame(ptr: *anyopaque) void {
    const self: *Workbench = @ptrCast(@alignCast(ptr));
    loadTerminalFamilies(self);
    if (self.model_services) |host| host.beforeFrame(&self.shell.preferences);
}

fn settingsAfterFrame(ptr: *anyopaque) void {
    const self: *Workbench = @ptrCast(@alignCast(ptr));
    const window = self.settings_window.?;
    const waker = window.waker();
    if (self.model_services) |host| host.afterWindowFrame(&self.shell.preferences, window, self.shell.locale);
    partners.update(self, waker);
    updateLogViewer(self, window);
    if (self.shell.preferences.requested != null or self.shell.security.prompt.result != null) self.window.waker().wake();
}

fn saveTheme(self: *Workbench, name: []const u8) void {
    const picker = &self.shell.theme_picker;
    const dir = self.extensions.?.config.?; // Persistence requires an open configuration.
    const system = systemAppearance();
    const theme = self.config.projectNamedTheme(name).?;
    defer self.window.waker().wake();
    const next = settings.Config.saveTheme(
        self.allocator,
        self.io,
        dir,
        name,
        theme.appearance,
        system,
    ) catch {
        self.log.warn("app.theme.save_failed", .{ .code = base.Code.storage });
        picker.save_failed = true;
        picker.preview = name;
        return;
    };
    picker.choice = .configured;
    picker.open = false;
    self.replaceConfig(next);
}

/// Applies pending settings changes after the main window frame.
pub fn afterFrame(self: *Workbench) void {
    const picker = &self.shell.theme_picker;
    const page = &self.shell.preferences;
    loadTerminalFamilies(self);
    var update_appearance = false;
    if (picker.requested) |choice| {
        picker.requested = null;
        if (!picker.persist) {
            picker.choice = choice;
        } else if (picker.open) {
            saveTheme(self, choice.named);
        }
    }
    const icon_picker = &self.shell.icon_picker;
    if (icon_picker.requested) |choice| {
        icon_picker.requested = null;
        if (!icon_picker.persist) {
            icon_picker.choice = choice;
        } else if (icon_picker.open) {
            file_icons.save(self, choice.named);
        }
    }
    if (page.requested) |change| {
        page.requested = null;
        switch (change) {
            .zoom => |step| {
                applyZoom(self, step);
                update_appearance = true;
            },
            .terminal => |edit| applyTerminalSettings(self, .{ .terminal = edit }),
            .edit_terminal_json => applyTerminalSettings(self, .edit_terminal_json),
            .reload_terminal_json => applyTerminalSettings(self, .reload_terminal_json),
            .general => |edit| if (edit == .trust_all_worktrees and edit.trust_all_worktrees) trust.requestBlanket(self) else saveGeneral(self, edit),
            .settings_profile => |name| applyProfile(self, name),
            .appearance => |edit| saveAppearance(self, edit),
            .edit_appearance_json => applyAppearanceJson(self, false),
            .reload_appearance_json => applyAppearanceJson(self, true),
            .editor => |edit| saveEditor(self, edit),
            .open_keymap => {
                page.open = false;
                close(self);
                self.shell.dispatchCommand(&self.window.ctx, .view_keymap);
                if (!self.terminal_fixture) self.window.activate();
                wakeSettings(self);
            },
            .base_keymap => |preset| applyKeymap(self, .{ .preset = preset }),
            .edit_keymap_settings => applyKeymap(self, .edit_settings),
            .reload_keymap_settings => applyKeymap(self, .reload),
        }
    }
    const keymap = &self.shell.keymap;
    if (keymap.requested) |request| {
        keymap.requested = null;
        applyKeymap(self, .{ .shortcut = request });
    } else if (keymap.file_requested or keymap.reload_requested) {
        const action: KeymapAction = if (keymap.file_requested) .edit_keys else .reload;
        keymap.file_requested = false;
        keymap.reload_requested = false;
        applyKeymap(self, action);
    }
    if (self.applied_theme_name) |name| {
        update_appearance = update_appearance or !std.mem.eql(u8, name, picker.effectiveName());
    }
    if (update_appearance) settingsChanged(self);
    if (file_icons.sync(self)) self.window.waker().wake();
    if (update_appearance) wakeSettings(self);
    if (self.native_settings and page.open and (page.focus_content or self.settings_window == null)) {
        open(self, true, null) catch {
            self.log.warn("app.settings.window_failed", .{});
            self.native_settings = false;
            page.native = false;
            self.window.waker().wake();
        };
    }
    if (self.settings_window == null) {
        if (self.model_services) |host| host.afterWindowFrame(page, self.window, self.shell.locale);
        partners.update(self, self.window.waker());
        updateLogViewer(self, self.window);
    }
}

fn logRefreshDue(active: bool, visible: bool, manual: bool, deadline: ?i96, now: i96) bool {
    return active and visible and (manual or now >= (deadline orelse now));
}

test "log refresh respects visibility and page selection even for manual requests" {
    const t = std.testing;
    try t.expect(!logRefreshDue(false, true, true, null, 0));
    try t.expect(!logRefreshDue(true, false, true, null, 0));
    try t.expect(logRefreshDue(true, true, false, null, 0));
    try t.expect(!logRefreshDue(true, true, false, 2, 1));
    try t.expect(logRefreshDue(true, true, false, 2, 2));
    try t.expect(logRefreshDue(true, true, true, 2, 1));
}

fn updateLogViewer(self: *Workbench, window: *ui.platform.Window) void {
    const page = &self.shell.preferences;
    const viewer = &page.logs;
    const active = page.isShowingLogs();
    if (viewer.requested) |edit| {
        viewer.requested = null;
        if (active) switch (edit) {
            .log_visible, .log_level => saveGeneral(self, edit),
            else => unreachable,
        };
    }
    if (!active or viewer.source == null) {
        self.log_refresh_at = null;
        viewer.refresh_requested = false;
        viewer.open_requested = false;
        return;
    }
    if (viewer.open_requested) {
        viewer.open_requested = false;
        viewer.notice = .none;
        if (viewer.source.?.folder) |folder| @import("platform/windows/log_viewer_folder.zig").open(self.allocator, self.io, folder) catch {
            viewer.notice = .folder_failed;
        };
        window.waker().wake();
    }
    if (!viewer.visible) {
        self.log_refresh_at = null;
        viewer.refresh_requested = false;
        return;
    }
    const now = std.Io.Timestamp.now(self.io, .awake).nanoseconds;
    if (logRefreshDue(active, viewer.visible, viewer.refresh_requested, self.log_refresh_at, now)) {
        viewer.refresh(self.allocator);
        self.log_refresh_at = now + 2 * std.time.ns_per_s;
        window.waker().wake();
    }
    window.requestFrameAfter(@intCast(@divFloor(self.log_refresh_at.? - now + std.time.ns_per_ms - 1, std.time.ns_per_ms)));
}

pub fn saveGeneral(self: *Workbench, edit: settings.General.Change) void {
    const logging = edit == .log_level or edit == .log_visible;
    if (edit == .log_level and self.log_level_pinned) return;
    const dir = self.config_dir orelse {
        if (logging) {
            self.shell.preferences.logs.notice = .save_failed;
            wakeSettings(self);
        }
        return;
    };
    const page = &self.shell.preferences;
    defer wakeSettings(self);
    switch (edit) {
        .log_level, .log_visible => {
            const change: settings.Config.LogEdit = switch (edit) {
                .log_level => |value| .{ .log_level = value },
                .log_visible => |value| .{ .log_visible = value },
                else => unreachable,
            };
            const saved = settings.Config.saveLogPreferences(self.allocator, self.io, dir, change) catch {
                page.logs.notice = .save_failed;
                self.log.warn("app.logging.preferences_save_failed", .{ .code = base.Code.storage });
                return;
            };
            self.config.general.log_level = saved.level;
            self.config.general.log_visible = saved.visible;
            projectGeneral(self);
            page.logs.notice = .none;
        },
        else => {
            const next = settings.Config.saveGeneral(self.allocator, self.io, dir, edit) catch {
                page.general_save_failed = true;
                self.log.warn("app.general.save_failed", .{ .code = base.Code.storage });
                return;
            };
            self.replaceConfig(next);
            page.general_save_failed = false;
        },
    }
}

fn saveAppearance(self: *Workbench, edit: settings.AppearanceSettings.Change) void {
    const page = &self.shell.preferences;
    defer wakeSettings(self);
    const next = if (self.config_dir) |dir| settings.Config.saveAppearance(self.allocator, self.io, dir, edit) else error.ConfigUnavailable;
    if (next) |config| {
        switch (edit) {
            .ui_language => self.locale_override = null,
            .theme_variant, .theme_name, .theme_mode, .theme_light, .theme_dark => self.shell.theme_picker.choice = .configured,
            .icon_variant, .icon_name, .icon_mode, .icon_light, .icon_dark => self.shell.icon_picker.choice = .configured,
            else => {},
        }
        self.replaceConfig(config);
        page.appearance_save_failed = false;
    } else |_| {
        page.appearance_save_failed = true;
        self.log.warn("app.appearance.save_failed", .{ .code = base.Code.storage });
    }
}

fn saveEditor(self: *Workbench, edit: settings.editor.Change) void {
    const page = &self.shell.preferences;
    defer wakeSettings(self);
    const next = if (self.config_dir) |dir| settings.Config.saveEditor(self.allocator, self.io, dir, edit, self.config.profiles.active) else error.ConfigUnavailable;
    if (next) |config| {
        self.replaceConfig(config);
        page.editor_save_failed = false;
    } else |_| {
        page.editor_save_failed = true;
        self.log.warn("app.editor.save_failed", .{ .code = base.Code.storage });
    }
}

fn applyAppearanceJson(self: *Workbench, reload: bool) void {
    defer wakeSettings(self);
    const page = &self.shell.preferences;
    const failed = if (applyTerminalSettingsChecked(self, if (reload) .reload_terminal_json else .edit_settings_json)) false else |_| true;
    switch (page.section) {
        .editor, .languages_tools, .search_files, .window_layout, .panels, .debugger, .agent_chat => page.editor_save_failed = failed,
        else => page.appearance_save_failed = failed,
    }
}

fn applyProfile(self: *Workbench, name: ?[]const u8) void {
    const dir = self.config_dir orelse return;
    const page = &self.shell.preferences;
    defer wakeSettings(self);
    const next = (if (name) |key| settings.Config.loadProfile(self.allocator, self.io, dir, key) else settings.Config.load(self.allocator, self.io, dir)) catch {
        page.general_save_failed = true;
        return;
    };
    self.replaceConfig(next);
    page.general_save_failed = false;
}

const KeymapAction = union(enum) {
    preset: @import("autocode_settings_contract").BaseKeymap,
    shortcut: @import("autocode_settings_contract").KeymapEdit,
    edit_settings,
    edit_keys,
    reload,
};

fn applyKeymap(self: *Workbench, action: KeymapAction) void {
    defer wakeSettings(self);
    const page = &self.shell.preferences;
    const editor = &self.shell.keymap;
    if (applyKeymapChecked(self, action)) {
        page.keymap_save_failed = false;
        if (editor.open) editor.status = if (action == .edit_keys) .idle else .saved;
    } else |_| {
        page.keymap_save_failed = true;
        if (editor.open) editor.status = .failed;
        self.log.warn("app.keymap.settings_failed", .{ .code = base.Code.storage });
    }
}

fn applyKeymapChecked(self: *Workbench, action: KeymapAction) !void {
    const dir = self.config_dir orelse return error.ConfigUnavailable;
    const profile = self.config.profiles.active;
    switch (action) {
        .preset => |preset| self.replaceConfig(try settings.Config.saveBaseKeymap(
            self.allocator,
            self.io,
            dir,
            preset,
            profile,
        )),
        .shortcut => |edit| self.replaceConfig(try settings.Config.saveKeymap(
            self.allocator,
            self.io,
            dir,
            edit,
            profile,
        )),
        .edit_settings => try editPreferenceFile(self, .settings, "{}\n"),
        .edit_keys => try editPreferenceFile(self, .keymap, "[]\n"),
        .reload => try applyTerminalSettingsChecked(self, .reload_terminal_json),
    }
}

fn wakeSettings(self: *Workbench) void {
    self.window.waker().wake();
    if (self.settings_window) |window| if (!window.closed) window.waker().wake();
}

fn loadTerminalFamilies(self: *Workbench) void {
    const page = &self.shell.preferences;
    if (!page.open or (page.section != .terminal and page.section != .appearance)) return;
    const source = self.terminal_font_source orelse return;
    self.terminal_font_source = null;
    page.terminal_families = source.text.fontFamilies(source.arena) catch {
        self.log.warn("app.terminal.font_catalog_failed", .{ .code = base.Code.unavailable });
        return;
    };
    self.window.waker().wake();
    if (self.settings_window) |window| if (!window.closed) window.waker().wake();
}

const TerminalAction = union(enum) {
    terminal: settings.Terminal.Change,
    edit_terminal_json,
    reload_terminal_json,
    edit_settings_json,
};

fn applyTerminalSettings(self: *Workbench, action: TerminalAction) void {
    const page = &self.shell.preferences;
    page.terminal_save_failed = if (applyTerminalSettingsChecked(self, action))
        false
    else |_| failed: {
        self.log.warn("app.terminal.settings_failed", .{ .code = base.Code.storage });
        break :failed true;
    };
    wakeSettings(self);
}

fn applyTerminalSettingsChecked(self: *Workbench, action: TerminalAction) !void {
    const dir = self.config_dir orelse return error.ConfigUnavailable;
    switch (action) {
        .terminal => |edit| self.replaceConfig(try settings.Config.saveTerminal(
            self.allocator,
            self.io,
            dir,
            edit,
        )),
        .reload_terminal_json => {
            const next = if (self.config.profiles.active) |name|
                try settings.Config.loadProfile(self.allocator, self.io, dir, name)
            else
                try settings.Config.load(self.allocator, self.io, dir);
            self.replaceConfig(next);
            self.shell.preferences.general_save_failed = false;
        },
        .edit_terminal_json => try editPreferenceFile(self, .settings, "{\n  \"terminal\": {\n    \"env\": {}\n  }\n}\n"),
        .edit_settings_json => try editPreferenceFile(self, .settings, "{}\n"),
    }
}

fn editPreferenceFile(self: *Workbench, kind: @import("autocode_shell").SettingsDocument.Kind, initial: []const u8) !void {
    try @import("settings_document_host.zig").open(self, kind, initial);
    self.shell.preferences.open = false;
    close(self);
    if (!self.terminal_fixture) self.window.activate();
}
