//! Hidden-window checks for selecting and saving an installed icon theme.
const std = @import("std");
const Workbench = @import("workbench.zig").Workbench;
const settings = @import("autocode_settings");
const Dir = std.Io.Dir;
const eql = std.mem.eql;

/// Exercises an already-open package picker. The caller supplies an isolated config directory.
pub fn run(app: *Workbench) !void {
    const picker = &app.shell.icon_picker;
    const provider = app.icons orelse return error.IconProviderMissing;
    const window = app.window;
    const dir = app.extensions.?.config.?;
    const id = picker.package_filter orelse return error.IconPickerMissing;
    if (!picker.open or window.ctx.focus == 0) return error.IconPickerMissing;

    const fallback = provider.fallback orelse return error.DefaultIconsMissing;
    const default_icon = settings.icons.fileIcon(&fallback.theme, null, "build.zig") orelse
        return error.DefaultIconsMissing;
    const default_svg = fallback.pack.resource(default_icon.path) orelse
        return error.DefaultIconsMissing;
    const original = provider.entry;
    const before = try readSettings(app, dir);
    defer if (before) |bytes| app.allocator.free(bytes);

    window.ctx.input.pushKey(.{ .key = .down });
    window.frame();
    const name = picker.preview orelse return error.IconPreviewMissing;
    const expected = app.config.iconThemeNamed(name) orelse return error.IconPreviewMissing;
    if (expected != provider.entry or !eql(u8, expected.theme.package_id orelse "", id))
        return error.IconPreviewMissing;
    const icons = app.shell.workspace.icons.provider orelse return error.IconProviderMissing;
    const sources = icons.file(icons.ptr, "build.zig");
    if (!eql(u8, sources.backup orelse "", default_svg)) return error.IconFallbackMissing;

    window.ctx.input.pushKey(.{ .key = .escape });
    window.frame();
    if (picker.open or provider.entry != original) return error.IconPreviewNotReverted;
    const after = try readSettings(app, dir);
    defer if (after) |bytes| app.allocator.free(bytes);
    if ((before == null) != (after == null) or !eql(u8, before orelse "", after orelse ""))
        return error.IconCancelWroteSettings;

    if (!picker.openPackage(id)) return error.IconPickerMissing;
    window.frame();
    window.ctx.input.pushKey(.{ .key = .down });
    window.frame();
    const selection = try app.allocator.dupe(
        u8,
        picker.preview orelse return error.IconPreviewMissing,
    );
    defer app.allocator.free(selection);
    window.ctx.input.pushKey(.{ .key = .enter });
    window.frame();
    if (picker.open or !eql(u8, picker.confirmedName(), selection)) return error.IconSwitchFailed;
    const active = provider.entry orelse return error.IconSwitchFailed;
    if (!eql(u8, active.theme.name, selection)) return error.IconSwitchFailed;
    var reloaded = try settings.Config.load(app.allocator, app.io, dir);
    defer reloaded.deinit();
    const saved = reloaded.iconTheme(@import("settings_window.zig").systemAppearance()) orelse
        return error.IconNotSaved;
    if (!eql(u8, saved.theme.name, selection)) return error.IconNotSaved;
}

/// Returns owned settings bytes, or null if no settings file exists.
pub fn readSettings(app: *Workbench, dir: Dir) !?[]u8 {
    return dir.readFileAlloc(app.io, "settings.json", app.allocator, .limited(4 << 20)) catch |err|
        switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
}
