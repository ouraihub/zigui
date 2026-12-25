//! Projects the active configuration and session overrides onto the workbench and both windows.
const std = @import("std");
const ui = @import("zigui_ui");
const settings = @import("autocode_settings");
const appearance = @import("../../platform/windows/window/appearance.zig");
const file_icons = @import("../extensions/icon_provider.zig");
const Workbench = @import("../../workbench.zig").Workbench;
const trust = @import("../workspace/workspace_trust.zig");
const Locale = @import("autocode_i18n").Locale;

/// Reads the operating system appearance.
pub fn systemAppearance() settings.Appearance {
    return if (appearance.prefersDark()) .dark else .light;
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
    space.system_auto_hide_scrollbars = appearance.autoHideScrollbars();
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
    @import("../agents/agent_chat_host.zig").project(self);
    _ = file_icons.sync(self);
}

/// Rust `adjust_buffer_font_size` / `reset_buffer_font_size`: a session override of the
/// configured size, clamped to 6–100 px and never written to settings.json. The app has no
/// separate UI-font zoom, so Reset All Zoom clears the same override.
pub fn applyZoom(self: *Workbench, step: @import("autocode_shell").SettingsZoom) void {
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
    viewer.level_pinned = self.log_level_pinned;
    var level = self.config.general.log_level;
    if (self.log_level_runtime) |threshold| {
        if (viewer.level_pinned) {
            level = @fromBackingInt(@as(u2, @intCast(threshold.load(.monotonic))));
        } else {
            threshold.store(@backingInt(level), .monotonic);
        }
    }
    if (viewer.level != level) viewer.reveal = true;
    viewer.level = level;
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
        pane.system_auto_hide_scrollbars = appearance.autoHideScrollbars();
        pane.font = page.terminal_font;
    }
}

/// Restores the native settings palette for the built-in light theme.
pub fn settingsWindowTheme(theme: ui.Theme, name: []const u8) ui.Theme {
    if (!std.mem.eql(u8, name, settings.light_theme_name)) return theme;
    var result = theme;
    // Rust SettingsWindow uses the original light palette, not the workbench chrome overrides.
    result.title_background = .hex(0xdcdcdd);
    result.panel_background = .hex(0xebebec);
    result.content_background = .hex(0xfafafa);
    return result;
}
