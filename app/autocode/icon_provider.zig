//! Resolves the shell's file, folder and chevron icons from the configured icon theme.
const std = @import("std");
const settings = @import("autocode_settings");
const FileIcons = @import("autocode_shell").FileIconsProvider;
const icons = settings.icons;
const package = @import("autocode_extensions").package;
const Entry = settings.extension_icons.Entry;
const Workbench = @import("workbench.zig").Workbench;
const settings_window = @import("settings_window.zig");
const base = @import("zigui_base");
const Io = std.Io;

/// Reads the shipped fallback family once, without installing an extension.
pub fn loadDefaults(arena: std.mem.Allocator, io: Io, exe_dir: Io.Dir) ![]const Entry {
    const defaults = try package.openChild(io, exe_dir, "defaults");
    defer defaults.close(io);
    const dir = try package.openChild(io, defaults, "symbols");
    defer dir.close(io);
    const pack = try package.read(arena, io, dir);
    return settings.extension_icons.collect(arena, &.{pack});
}

/// Saves a confirmed choice and publishes the validated configuration.
pub fn save(app: *Workbench, name: ?[]const u8) void {
    const picker = &app.shell.icon_picker;
    defer app.window.waker().wake();
    const dir = if (app.extensions) |host| host.config else null;
    const next = if (dir) |valid|
        settings.Config.saveIconTheme(app.allocator, app.io, valid, name, settings_window.systemAppearance())
    else
        error.ThemeUnavailable;
    if (next) |config| {
        picker.choice = .configured;
        app.shell.preferences.icon_save_failed = false;
        app.replaceConfig(config);
    } else |_| {
        app.log.warn("app.icons.save_failed", .{ .code = base.Code.storage });
        picker.save_failed = true;
        app.shell.preferences.icon_save_failed = true;
    }
}

/// Applies the preview (if open), otherwise the confirmed theme, to the tree.
pub fn sync(app: *Workbench) bool {
    const system = settings_window.systemAppearance();
    const picker = &app.shell.icon_picker;
    const configured = app.config.iconTheme(system);
    picker.configured_name = if (configured) |entry| entry.theme.name else "";
    const confirmed = app.config.iconThemeNamed(picker.confirmedName());
    app.shell.preferences.icon_theme = if (confirmed) |entry| entry.theme.name else null;
    const provider = app.icons orelse return false;
    const active = app.config.iconThemeNamed(picker.effectiveName());
    const fallback = provider.defaultEntry(app.config.icon_theme_setting.effectiveAppearance(system));
    const changed = provider.entry != active or provider.fallback != fallback;
    provider.entry = active;
    provider.fallback = fallback;
    app.shell.workspace.icons.provider = provider.provider();
    return changed;
}

pub const Provider = struct {
    /// Active extension variant, borrowed from the live configuration.
    entry: ?*const Entry = null,
    /// Shipped Symbols variants, owned by the startup arena.
    defaults: []const Entry = &.{},
    fallback: ?*const Entry = null,

    fn defaultEntry(self: *const Provider, appearance: settings.Appearance) ?*const Entry {
        const wanted: icons.Appearance = if (appearance == .dark) .dark else .light;
        for (self.defaults) |*entry| {
            if (entry.theme.appearance == wanted) return entry;
        }
        return null;
    }

    pub fn provider(self: *Provider) ?FileIcons {
        if (self.entry == null and self.fallback == null) return null;
        return .{ .ptr = self, .file = file, .folder = folder, .chevron = chevron };
    }

    fn sources(self: *const Provider, primary: ?icons.Icon, backup: ?icons.Icon) FileIcons.Sources {
        return .{ .primary = self.bytes(primary), .backup = self.bytes(backup) };
    }

    fn bytes(self: *const Provider, icon: ?icons.Icon) ?[]const u8 {
        const found = icon orelse return null;
        for ([_]?*const Entry{ self.entry, self.fallback }) |maybe| {
            const entry = maybe orelse continue;
            if (&entry.theme == found.theme) return entry.pack.resource(found.path);
        }
        return null;
    }

    fn file(ptr: *anyopaque, name: []const u8) FileIcons.Sources {
        const self: *Provider = @ptrCast(@alignCast(ptr));
        const fallback = if (self.fallback) |entry| &entry.theme else null;
        return self.sources(
            if (self.entry) |entry| icons.fileIcon(&entry.theme, fallback, name) else null,
            if (fallback) |theme| icons.fileIcon(theme, null, name) else null,
        );
    }

    fn folder(ptr: *anyopaque, name: []const u8, expanded: bool) FileIcons.Sources {
        const self: *Provider = @ptrCast(@alignCast(ptr));
        const fallback = if (self.fallback) |entry| &entry.theme else null;
        return self.sources(
            if (self.entry) |entry| icons.folderIcon(&entry.theme, fallback, name, expanded) else null,
            if (fallback) |theme| icons.folderIcon(theme, null, name, expanded) else null,
        );
    }

    fn chevron(ptr: *anyopaque, expanded: bool) FileIcons.Sources {
        const self: *Provider = @ptrCast(@alignCast(ptr));
        return self.sources(
            if (self.entry) |entry| icons.chevronIcon(&entry.theme, null, expanded) else null,
            if (self.fallback) |entry| icons.chevronIcon(&entry.theme, null, expanded) else null,
        );
    }
};
