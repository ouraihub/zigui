//! Editable preference controls and read-only keymap content for the settings page.
const ui = @import("zigui_ui");
const i18n = @import("autocode_i18n");
const std = @import("std");
const settings = @import("autocode_settings_contract");
const nav = @import("settings_nav.zig");
const ThemeChoice = settings.ThemeChoice;
const Page = @import("settings_page.zig").Page;

pub fn drawAppearance(self: *Page, c: *ui.Context, locale: i18n.Locale, theme: ThemeChoice, theme_name: []const u8, page: ui.Div, entry: ?nav.Entry, width: f32) ui.Id {
    if (entry) |item| {
        _ = pageHeader(c, locale, page, item);
        switch (item.content()) {
            .language => return drawLanguage(self, c, locale, width),
            .theme => return drawTheme(self, c, locale, theme, theme_name, width),
            .appearance => heading(c, localized(locale, "Theme and icons", "主题和图标")),
            else => unreachable,
        }
    } else _ = page.scrollY();
    const first = drawTheme(self, c, locale, theme, theme_name, width);
    if (entry != null) heading(c, localized(locale, "Language", "语言"));
    _ = drawLanguage(self, c, locale, width);
    return first;
}

pub fn drawTerminal(self: *Page, c: *ui.Context, locale: i18n.Locale, page: ui.Div, entry: nav.Entry, width: f32) ui.Id {
    const header = pageHeader(c, locale, page, entry);
    if (self.terminal_save_failed)
        ui.text(c, localized(locale, "Could not save or reload terminal settings.", "无法保存或重新加载终端设置。"), .{ .color = c.theme.muted, .wrap = true });
    const content = entry.content();
    var first = header;
    if (content != .terminal_font) {
        if (content == .terminal) heading(c, localized(locale, "Environment", "环境"));
        first = drawTerminalEnvironment(self, c, locale, width);
    }
    if (content != .terminal_environment) {
        if (content == .terminal) heading(c, localized(locale, "Font", "字体"));
        const font_focus = drawTerminalFont(self, c, locale, width);
        if (first == header) first = font_focus;
    }
    if (ui.button(c, localized(locale, "Reload terminal settings from JSON", "从 JSON 重新加载终端设置"), .{
        .key = "reload-terminal-json",
        .variant = .ghost,
        .truncate = true,
    }).clicked) self.requested = .{ .reload_terminal_json = {} };
    return first;
}

fn drawTerminalEnvironment(self: *Page, c: *ui.Context, locale: i18n.Locale, width: f32) ui.Id {
    const programs = [_][]const u8{ "cmd.exe", "pwsh.exe", "powershell.exe" };
    const shell_labels = [_][]const u8{ localized(locale, "System Default", "系统默认"), "Command Prompt (cmd)", "PowerShell (pwsh)", "Windows PowerShell" };
    const shell_index: ?usize = switch (self.terminal_settings.shell) {
        .system => 0,
        .program => |program| blk: {
            if (program.args.len == 0) {
                for (programs, 1..) |name, index| {
                    if (std.ascii.eqlIgnoreCase(name, program.program) or std.ascii.eqlIgnoreCase(name[0 .. name.len - ".exe".len], program.program))
                        break :blk index;
                }
            }
            break :blk null;
        },
    };
    const custom = localized(locale, "Custom (JSON)", "自定义（JSON）");
    const shell = field(c, "terminal-shell", localized(locale, "Shell", "Shell"), if (shell_index == null) self.terminal_settings.shell.program.program else null, &shell_labels, shell_index, custom, width);
    if (shell.picked) |index| self.requested = .{ .terminal = .{
        .shell = if (index == 0) .system else .{ .program = .{ .program = programs[index - 1] } },
    } };

    const directories = [_]settings.Terminal.Directory{ .current_file_directory, .current_project_directory, .first_project_directory, .always_home };
    const directory_labels = [_][]const u8{
        localized(locale, "Current File Directory", "当前文件目录"),
        localized(locale, "Current Project Directory", "当前项目目录"),
        localized(locale, "First Project Directory", "第一个项目目录"),
        localized(locale, "Home Directory", "用户主目录"),
    };
    const directory = self.terminal_settings.working_directory;
    const directory_index: ?usize = for (directories, 0..) |option, index| {
        if (std.meta.activeTag(directory) == std.meta.activeTag(option)) break index;
    } else null;
    if (field(c, "terminal-directory", localized(locale, "Working directory", "工作目录"), if (directory == .always) directory.always else null, &directory_labels, directory_index, custom, width).picked) |index|
        self.requested = .{ .terminal = .{ .working_directory = directories[index] } };

    if (ui.button(c, localized(locale, "Edit shell and working directory in JSON", "在 JSON 中编辑 Shell 和工作目录"), .{
        .key = "edit-terminal-json",
        .variant = .ghost,
        .truncate = true,
    }).clicked) self.requested = .{ .edit_terminal_json = {} };
    if (ui.button(c, localized(locale, "Edit environment variables in JSON", "在 JSON 中编辑环境变量"), .{
        .key = "edit-terminal-env",
        .truncate = true,
    }).clicked) self.requested = .{ .edit_terminal_json = {} };
    return shell.id;
}

fn drawTerminalFont(self: *Page, c: *ui.Context, locale: i18n.Locale, width: f32) ui.Id {
    const Terminal = settings.Terminal;
    const size = self.terminal_settings.font_size orelse self.terminal_buffer_font_size;
    const override = self.terminal_settings.font_size != null;
    heading(c, localized(locale, "Terminal font size", "终端字号"));
    {
        const row = ui.div(c).row().wFull().gap(c.theme.controls.gap).itemsCenter().shrink(0);
        defer row.end();
        if (ui.iconButton(c, "terminal-font-decrease", localized(locale, "Decrease terminal font size", "减小终端字号"), .minus, .{ .disabled = size <= Terminal.min_font_size }).clicked)
            self.requested = .{ .terminal = .{ .font_size = std.math.clamp(size - 1, Terminal.min_font_size, Terminal.max_font_size) } };
        ui.textf(c, .{}, "{d}", .{size});
        if (ui.iconButton(c, "terminal-font-increase", localized(locale, "Increase terminal font size", "增大终端字号"), .plus, .{ .disabled = size >= Terminal.max_font_size }).clicked)
            self.requested = .{ .terminal = .{ .font_size = std.math.clamp(size + 1, Terminal.min_font_size, Terminal.max_font_size) } };
        if (ui.button(c, localized(locale, "Reset", "重置"), .{ .key = "terminal-font-reset", .disabled = !override, .truncate = true }).clicked)
            self.requested = .{ .terminal = .{ .font_size = null } };
    }
    ui.divider(c);
    const family_label = localized(locale, "Terminal font family", "终端字体族");
    const trigger = blk: {
        const row = ui.div(c).row().wFull().itemsCenter().gap(c.theme.controls.gap);
        defer row.end();
        const label = ui.div(c).wFull().clip();
        heading(c, family_label);
        label.end();
        c.key("terminal-font-family");
        const button = ui.div(c).row().w(width).shrink(0).px(8).py(4).itemsCenter()
            .rounded(c.theme.radius).bg(c.theme.surface).clip();
        defer button.end();
        const hit = button.interact(.{ .name = family_label });
        c.node(button.index).semantic = .{ .button = .{} };
        _ = button.border(if (hit.focused) c.theme.focus else c.theme.border, 1);
        if (hit.hovered) _ = button.bg(c.theme.surface_hover);
        const name = ui.div(c).wFull().clip();
        ui.text(c, self.terminal_font.family orelse "Consolas", .{ .truncate = true });
        name.end();
        ui.icon(c, .chevron_down, null);
        break :blk hit;
    };
    if (trigger.clicked) self.terminal_font_picker.open = true;
    if (self.terminal_font_picker.draw(c, locale, self.terminal_families)) |family|
        self.requested = .{ .terminal = .{ .font_family = family } };
    if (ui.button(c, localized(locale, "Reset font family", "重置字体族"), .{
        .key = "terminal-font-family-reset",
        .disabled = self.terminal_settings.font_family == null,
        .variant = .ghost,
    }).clicked) self.requested = .{ .terminal = .{ .font_family = null } };

    ui.divider(c);
    heading(c, localized(locale, "Fallback fonts", "后备字体"));
    if (self.terminal_font.fallbacks.len != 0) {
        const names = std.mem.join(c.alloc(), ", ", self.terminal_font.fallbacks) catch
            @panic("terminal font settings: out of memory");
        ui.text(c, names, .{ .wrap = true, .color = c.theme.muted });
    } else {
        ui.text(c, localized(locale, "Windows default fallback", "Windows 默认后备字体"), .{
            .color = c.theme.muted,
            .wrap = true,
        });
    }
    if (ui.button(c, localized(locale, "Edit fallback fonts in JSON", "在 JSON 中编辑后备字体"), .{
        .key = "edit-terminal-fallbacks",
        .truncate = true,
    }).clicked) self.requested = .{ .edit_terminal_json = {} };
    return trigger.id;
}

pub fn drawKeymap(bindings: []const settings.Binding, c: *ui.Context, locale: i18n.Locale, page: ui.Div, entry: nav.Entry) ui.Id {
    const header = pageHeader(c, locale, page, entry);
    if (bindings.len == 0) {
        ui.text(c, locale.text(.keymap_empty), .{ .wrap = true, .color = c.theme.muted });
        return header;
    }
    ui.text(c, locale.text(.keymap_read_only), .{ .wrap = true, .color = c.theme.muted });
    bindingRow(c, .{ locale.text(.keymap_keys), locale.text(.keymap_action), locale.text(.keymap_context) }, true);
    for (bindings) |binding| bindingRow(c, .{
        binding.keystrokes,
        binding.action.name,
        if (binding.context.len == 0) locale.text(.keymap_global) else binding.context,
    }, false);
    return header;
}

fn drawTheme(self: *Page, c: *ui.Context, locale: i18n.Locale, theme: ThemeChoice, theme_name: []const u8, width: f32) ui.Id {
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
    const theme_select = field(c, "theme", locale.text(.settings_theme), theme_name, &themes, theme_index, theme_name, width);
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
    if (field(c, "density", locale.text(.settings_density), null, &densities, density_index, "", width).picked) |index| {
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
        const result = field(c, "icons", locale.text(.settings_icons), null, names, current, "", width);
        if (result.picked) |index| self.requested = .{ .icon_theme = if (index == 0)
            null
        else
            names[index] };
        if (self.icon_save_failed)
            ui.text(c, locale.text(.theme_save_failed), .{ .color = c.theme.muted });
    }
    return theme_select.id;
}

fn drawLanguage(self: *Page, c: *ui.Context, locale: i18n.Locale, width: f32) ui.Id {
    const locales = [_][]const u8{ "English", "简体中文" };
    const locale_index: usize = if (locale == .en) 0 else 1;
    const language = field(c, "locale", locale.text(.settings_language), null, &locales, locale_index, "", width);
    if (language.picked) |index| {
        self.requested = .{ .locale = if (index == 0) .en else .zh_cn };
    }
    return language.id;
}

pub fn localized(locale: i18n.Locale, en: []const u8, zh: []const u8) []const u8 {
    return (nav.Title{ .en = en, .zh = zh }).text(locale);
}

pub fn pageHeader(c: *ui.Context, locale: i18n.Locale, page: ui.Div, entry: nav.Entry) ui.Id {
    const m = c.theme.controls;
    _ = page.p(2 * m.gap).scrollY();
    const root: nav.Entry = .{ .section = entry.section };
    const top = ui.div(c).wFull().gap(m.inset).shrink(0).rounded(c.theme.radius);
    defer top.end();
    if (entry.topic_index != null) ui.text(c, root.label(locale), .{ .color = c.theme.muted, .truncate = true });
    const label = entry.label(locale);
    ui.text(c, label, .{ .weight = .semibold, .size = 1.25 * c.theme.font_size, .wrap = true });
    const node = c.node(top.index);
    node.name = label;
    node.semantic = .group;
    node.focusable = true;
    if (c.focus == top.id()) _ = top.border(c.theme.focus, m.focus_width);
    return top.id();
}

fn bindingRow(c: *ui.Context, cells: [3][]const u8, header: bool) void {
    const row = ui.div(c).row().wFull().gap(c.theme.controls.gap).shrink(0);
    defer row.end();
    for (cells, 0..) |cell, index| {
        const column = ui.div(c).w(0).grow(1);
        defer column.end();
        ui.text(c, cell, .{ .weight = if (header) .semibold else .regular, .mono = !header and index == 0, .wrap = true });
    }
}

/// A labelled row: name and optional detail on the left, a dropdown on the right.
fn field(
    c: *ui.Context,
    key: []const u8,
    name: []const u8,
    detail: ?[]const u8,
    choices: []const []const u8,
    selected: ?usize,
    placeholder: []const u8,
    width: f32,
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
        .width = width,
        .placeholder = placeholder,
    });
}

pub fn heading(c: *ui.Context, label: []const u8) void {
    ui.text(c, label, .{ .weight = .semibold, .truncate = true });
}
