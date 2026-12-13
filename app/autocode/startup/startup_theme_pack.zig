//! Startup theme-pack selection and hidden extension install/import checks.
const std = @import("std");
const settings = @import("autocode_settings");
const settings_projection = @import("../host/settings/settings_projection.zig");
const Workbench = @import("../workbench.zig").Workbench;
const ThemeAction = @import("startup_cli.zig").ThemeAction;
const icon_smoke = @import("icon_smoke.zig");

pub fn checkExtension(app: *Workbench, action: ThemeAction, arena: std.mem.Allocator) !void {
    const window = app.window;
    window.frame();
    app.shell.dispatchCommand(&window.ctx, .open_extensions);
    window.frame();
    const original = window.ctx.theme;
    const original_icons = try arena.dupe(u8, app.shell.icon_picker.confirmedName());
    switch (action) {
        .import => |path| @import("../host/extensions/extension_actions.zig").changeExtension(app, .import, path),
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
        return icon_smoke.run(app);
    }
    const id = app.shell.theme_picker.package_filter orelse return error.ThemePickerMissing;
    return smokePack(app, id);
}

pub fn openPackPicker(app: *Workbench, id: []const u8) error{ThemePackUnavailable}!void {
    if (!app.shell.theme_picker.openPackage(id)) return error.ThemePackUnavailable;
    app.window.frame();
}

pub fn smokePack(app: *Workbench, id: []const u8) !void {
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
        const system = settings_projection.systemAppearance();
        const persisted = reloaded.projectUi(system);
        if (!std.mem.eql(u8, picker.confirmedName(), reloaded.configuredThemeName(system)) or
            !std.meta.eql(expected.theme, persisted.theme) or
            !app.shell.workspace.syntax.eql(persisted.syntax) or
            persisted.buffer_font_size != expected.buffer_font_size) return error.ThemeNotPersisted;
    } else if (picker.choice != .named or !std.mem.eql(u8, picker.choice.named, preview)) {
        return error.ThemeSwitchFailed;
    }
}
