//! Resolves the shell's file, folder and chevron icons from the configured icon theme.
const std = @import("std");
const settings = @import("autocode_settings");
const FileIcons = @import("autocode_shell").FileIconsProvider;
const icons = settings.icons;
const embedded = @import("autocode_default_icons");
const Entry = settings.extension_icons.Entry;
const Workbench = @import("../../workbench.zig").Workbench;
const settings_projection = @import("../settings/settings_projection.zig");
const package = @import("autocode_extensions").package;
const base = @import("zigui_base");

/// Parses the shipped theme index. Its SVGs are immutable executable data.
pub fn loadDefaults(arena: std.mem.Allocator) icons.Error![]const icons.Theme {
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, embedded.family, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidIconTheme,
    };
    return icons.parseFamily(arena, root, null);
}

/// Saves a confirmed choice and publishes the validated configuration.
pub fn save(app: *Workbench, name: ?[]const u8) void {
    const picker = &app.shell.icon_picker;
    defer app.window.waker().wake();
    const dir = if (app.extensions) |host| host.config else null;
    const next = if (dir) |valid|
        settings.Config.saveIconTheme(app.allocator, app.io, valid, name, settings_projection.systemAppearance())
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
    const system = settings_projection.systemAppearance();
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
    /// Parsed light/dark Symbols variants, owned by the startup arena.
    defaults: []const icons.Theme = &.{},
    fallback: ?*const icons.Theme = null,

    fn defaultEntry(self: *const Provider, appearance: settings.Appearance) ?*const icons.Theme {
        const wanted: icons.Appearance = if (appearance == .dark) .dark else .light;
        for (self.defaults) |*theme| {
            if (theme.appearance == wanted) return theme;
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

    pub fn bytes(self: *const Provider, icon: ?icons.Icon) ?[]const u8 {
        const found = icon orelse return null;
        if (self.entry) |entry| {
            if (found.theme == &entry.theme) return entry.pack.resource(found.path);
        }
        if (found.theme == self.fallback) return defaultResource(found.path);
        return null;
    }

    fn file(ptr: *anyopaque, name: []const u8) FileIcons.Sources {
        const self: *Provider = @ptrCast(@alignCast(ptr));
        const fallback = self.fallback;
        return self.sources(
            if (self.entry) |entry| icons.fileIcon(&entry.theme, fallback, name) else null,
            if (fallback) |theme| icons.fileIcon(theme, null, name) else null,
        );
    }

    fn folder(ptr: *anyopaque, name: []const u8, expanded: bool) FileIcons.Sources {
        const self: *Provider = @ptrCast(@alignCast(ptr));
        const fallback = self.fallback;
        return self.sources(
            if (self.entry) |entry| icons.folderIcon(&entry.theme, fallback, name, expanded) else null,
            if (fallback) |theme| icons.folderIcon(theme, null, name, expanded) else null,
        );
    }

    fn chevron(ptr: *anyopaque, expanded: bool) FileIcons.Sources {
        const self: *Provider = @ptrCast(@alignCast(ptr));
        return self.sources(
            if (self.entry) |entry| icons.chevronIcon(&entry.theme, null, expanded) else null,
            if (self.fallback) |theme| icons.chevronIcon(theme, null, expanded) else null,
        );
    }
};

fn defaultResource(path: []const u8) ?[]const u8 {
    return embedded.resources.get(if (std.mem.startsWith(u8, path, "./")) path[2..] else path);
}

test "embedded default icons cover both variants and all their resources" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var host: Provider = .{ .defaults = try loadDefaults(a) };
    for ([_]settings.Appearance{ .light, .dark }) |appearance| {
        const theme = host.defaultEntry(appearance) orelse return error.DefaultThemeMissing;
        host.fallback = theme;
        const provider = host.provider() orelse return error.DefaultProviderMissing;
        try t.expect(provider.file(provider.ptr, "build.zig").backup != null);
        try t.expect(provider.folder(provider.ptr, "src", true).backup != null);
        for (try icons.resources(a, theme)) |path| {
            if (package.isBuiltinIcon(path)) continue;
            if (host.bytes(.{ .theme = theme, .path = path }) == null) return error.DefaultResourceMissing;
        }
    }
}
