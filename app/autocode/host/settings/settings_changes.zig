//! Applies workbench preference edits and profile changes, reporting failures to the owning page.
const base = @import("zigui_base");
const settings = @import("autocode_settings");
const Workbench = @import("../../workbench.zig").Workbench;
const projection = @import("settings_projection.zig");
/// Commits the picker selection, retaining the preview on failure.
pub fn saveTheme(self: *Workbench, name: []const u8) void {
    const picker = &self.shell.theme_picker;
    const dir = self.extensions.?.config.?; // Persistence requires an open configuration.
    const system = projection.systemAppearance();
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

/// Logging edits update the live thresholds without replacing the snapshot.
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
            projection.projectGeneral(self);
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

/// Clears session overrides only after the configured value is saved.
pub fn saveAppearance(self: *Workbench, edit: settings.AppearanceSettings.Change) void {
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

/// Saves an editor change against the active profile.
pub fn saveEditor(self: *Workbench, edit: settings.editor.Change) void {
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

/// Switches the active profile for this window only.
pub fn applyProfile(self: *Workbench, name: ?[]const u8) void {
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

/// Requests a frame for both live windows.
pub fn wakeSettings(self: *Workbench) void {
    self.window.waker().wake();
    if (self.settings_window) |window| if (!window.closed) window.waker().wake();
}
