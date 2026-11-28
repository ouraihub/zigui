//! Workbench preferences. The host applies changes after the frame, without writing files.
const ui = @import("zigui_ui");
const i18n = @import("autocode_i18n");
const std = @import("std");
const settings = @import("autocode_settings");
const ThemeChoice = settings.ThemeChoice;

/// Session-only spacing preference; it does not change editor text size.
pub const Density = enum { standard, compact };

/// One preference change for the host to apply after building the view.
pub const Change = union(enum) {
    theme: ThemeChoice,
    density: Density,
    locale: i18n.Locale,
    /// Theme name, or null to use the built-in default.
    icon_theme: ?[]const u8,
};

const select_width = 200;

/// Retains page visibility and the workbench's current density; no config or I/O ownership.
pub const Page = struct {
    open: bool = false,
    density: Density = .standard,
    requested: ?Change = null,
    /// Installed icon theme metadata and the confirmed choice, borrowed from config.
    icon_themes: []const settings.ThemeInfo = &.{},
    icon_theme: ?[]const u8 = null,
    icon_save_failed: bool = false,

    /// Renders the current session values and queues at most one change per input event.
    pub fn draw(
        self: *Page,
        c: *ui.Context,
        locale: i18n.Locale,
        theme: ThemeChoice,
        theme_name: []const u8,
    ) void {
        const m = c.theme.controls;
        const line = c.text.lineHeight(.{ .size = c.theme.font_size });
        const row_h = line + 2 * m.button_pad_y;
        const dialog = ui.dialog(c, "workbench-settings", &self.open, .{
            .w = 440,
            .h = 4 * row_h + 3 * line + 7 * m.gap,
        }) orelse return;
        defer dialog.end();
        const title = locale.text(.settings_title);
        dialog.setName(title);
        _ = dialog.panel.scrollY();
        {
            const bar = ui.div(c).row().wFull().gap(m.gap).itemsCenter().shrink(0);
            defer bar.end();
            heading(c, title);
            ui.spacer(c);
            if (ui.button(c, locale.text(.settings_close), .{
                .key = "close",
                .variant = .ghost,
                .truncate = true,
            }).clicked) {
                dialog.dismiss();
                return;
            }
        }
        ui.text(c, locale.text(.theme_session_only), .{ .color = c.theme.muted, .wrap = true });
        const themes = [_][]const u8{
            locale.text(.theme_configured),
            locale.text(.theme_light),
            locale.text(.theme_dark),
        };
        const theme_index: ?usize = switch (theme) {
            .configured => 0,
            .named => |name| if (std.mem.eql(u8, name, settings.light_theme_name))
                1
            else if (std.mem.eql(u8, name, settings.dark_theme_name))
                2
            else
                null,
        };
        const theme_select = field(c, "theme", locale.text(.settings_theme), theme_name, &themes, theme_index, theme_name);
        if (theme_select.picked) |index| self.requested = .{ .theme = switch (index) {
            0 => .configured,
            1 => .{ .named = settings.light_theme_name },
            else => .{ .named = settings.dark_theme_name },
        } };
        const densities = [_][]const u8{
            locale.text(.settings_density_default),
            locale.text(.settings_density_compact),
        };
        const density_index: usize = if (self.density == .standard) 0 else 1;
        if (field(c, "density", locale.text(.settings_density), null, &densities, density_index, "").picked) |index| {
            self.requested = .{ .density = if (index == 0) .standard else .compact };
        }
        {
            const names = c.alloc().alloc([]const u8, self.icon_themes.len + 1) catch
                @panic("icon settings: out of memory");
            names[0] = locale.text(.settings_icons_builtin);
            var current: usize = 0;
            for (self.icon_themes, names[1..], 1..) |theme_entry, *slot, index| {
                slot.* = theme_entry.name;
                if (std.mem.eql(u8, theme_entry.name, self.icon_theme orelse "")) current = index;
            }
            const result = field(c, "icons", locale.text(.settings_icons), null, names, current, "");
            if (result.picked) |index| self.requested = .{ .icon_theme = if (index == 0)
                null
            else
                names[index] };
            if (self.icon_save_failed)
                ui.text(c, locale.text(.theme_save_failed), .{ .color = c.theme.muted });
        }
        const locales = [_][]const u8{ "English", "简体中文" };
        const locale_index: usize = if (locale == .en) 0 else 1;
        if (field(c, "locale", locale.text(.settings_language), null, &locales, locale_index, "").picked) |index| {
            self.requested = .{ .locale = if (index == 0) .en else .zh_cn };
        }
        if (c.focus == 0) c.setFocus(theme_select.id);
    }
};

/// A labelled row: name and optional detail on the left, a dropdown on the right.
fn field(
    c: *ui.Context,
    key: []const u8,
    name: []const u8,
    detail: ?[]const u8,
    choices: []const []const u8,
    selected: ?usize,
    placeholder: []const u8,
) ui.SelectResponse {
    const m = c.theme.controls;
    c.key(key);
    const row = ui.div(c).row().wFull().gap(m.gap).itemsCenter().shrink(0);
    defer row.end();
    {
        const label = ui.div(c).column().grow(1).shrink(1).clip();
        defer label.end();
        heading(c, name);
        if (detail) |text| ui.text(c, text, .{ .color = c.theme.muted, .truncate = true });
    }
    return ui.select(c, name, choices, selected, .{
        .key = key,
        .width = select_width,
        .placeholder = placeholder,
    });
}

fn heading(c: *ui.Context, label: []const u8) void {
    ui.text(c, label, .{ .weight = .semibold, .truncate = true });
}
