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

// Rust SettingsWindow uses a 32 px content gutter and a 24 px top inset.
const terminal_gutter = 32;
const terminal_row_height = 74;
const terminal_control_height = 28;

pub fn drawTerminal(self: *Page, c: *ui.Context, locale: i18n.Locale, page: ui.Div, entry: nav.Entry, page_width: f32) ui.Id {
    const theme = c.theme;
    defer c.theme = theme;
    c.theme.font_size *= 0.875;
    c.theme.radius = 4;
    c.theme.controls.icon_size = 14;
    c.theme.controls.button_pad_x = 8;
    const gutter = @min(terminal_gutter, @max(0, page_width / 12));
    _ = page.px(gutter).gap(24);
    c.node(page.index).style.padding.top = 24;
    drawTerminalHeader(self, c, locale);

    const body = ui.div(c).wFull().h(0).grow(1).scrollY();
    defer body.end();
    drawTerminalTitle(c, locale, entry);
    if (self.terminal_save_failed)
        ui.text(c, localized(locale, "Could not save or reload terminal settings.", "无法保存或重新加载终端设置。"), .{ .color = c.theme.muted, .wrap = true });
    const content = entry.content();
    const available = @max(0, page_width - 2 * gutter);
    const stacked = available < 26 * c.theme.font_size;
    const width = @min(240, if (stacked) available else available / 2);
    var first: ui.Id = 0;
    if (content != .terminal_font) {
        if (content == .terminal) terminalSection(c, localized(locale, "Environment", "环境"));
        first = drawTerminalEnvironment(self, c, locale, width, stacked);
    }
    if (content != .terminal_environment) {
        if (content == .terminal) {
            ui.div(c).h(21).shrink(0).end();
            terminalSection(c, localized(locale, "Font", "字体"));
        }
        const font_focus = drawTerminalFont(self, c, locale, width, stacked);
        if (first == 0) first = font_focus;
    }
    ui.divider(c);
    const actions = ui.div(c).wFull().itemsEnd().py(12).shrink(0);
    defer actions.end();
    if (ui.button(c, localized(locale, "Reload terminal settings from JSON", "从 JSON 重新加载终端设置"), .{
        .key = "reload-terminal-json",
        .variant = .ghost,
        .truncate = true,
    }).clicked) self.requested = .{ .reload_terminal_json = {} };
    return first;
}

fn drawTerminalHeader(self: *Page, c: *ui.Context, locale: i18n.Locale) void {
    const bar = ui.div(c).row().wFull().h(22).shrink(0).itemsCenter().gap(8);
    defer bar.end();
    const badge = ui.div(c).row().hFull().px(4).center().rounded(c.theme.radius).bg(c.theme.surface_pressed);
    ui.text(c, localized(locale, "User", "用户"), .{ .color = c.theme.accent });
    badge.end();
    const name = ui.div(c).grow(1).shrink(1).clip();
    ui.text(c, "autocode", .{ .truncate = true });
    name.end();
    if (ui.button(c, localized(locale, "Edit in settings.json", "在 settings.json 中编辑"), .{
        .key = "edit-terminal-json",
        .height = 22,
        .truncate = true,
    }).clicked) self.requested = .{ .edit_terminal_json = {} };
}

fn drawTerminalTitle(c: *ui.Context, locale: i18n.Locale, entry: nav.Entry) void {
    const title = ui.div(c).wFull().minH(24).justifyCenter().shrink(0);
    ui.text(c, entry.label(locale), .{ .size = c.theme.font_size * (8.0 / 7.0), .wrap = true });
    title.end();
    ui.div(c).h(12).shrink(0).end();
}

fn terminalSection(c: *ui.Context, name: []const u8) void {
    const section = ui.div(c).wFull().h(27).py(2).shrink(0);
    terminalDetail(c, name);
    section.end();
}

fn drawTerminalEnvironment(self: *Page, c: *ui.Context, locale: i18n.Locale, width: f32, stacked: bool) ui.Id {
    const programs = [_][]const u8{ "cmd.exe", "pwsh.exe", "powershell.exe" };
    const shell_labels = [_][]const u8{ localized(locale, "System Default", "跟随系统"), "Command Prompt (cmd)", "PowerShell (pwsh)", "Windows PowerShell" };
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
    const shell = blk: {
        const row = terminalRow(c, stacked);
        defer row.end();
        const label = terminalLabel(c, stacked);
        terminalName(c, "Shell");
        terminalDetail(c, localized(locale, "Shell to use when opening a terminal.", "打开终端时使用的 Shell。"));
        if (shell_index == null) terminalDetail(c, self.terminal_settings.shell.program.program);
        label.end();
        break :blk terminalSelect(c, "terminal-shell", "Shell", &shell_labels, shell_index, custom, width);
    };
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
    {
        const row = terminalRow(c, stacked);
        defer row.end();
        const name = localized(locale, "Working directory", "工作目录");
        const label = terminalLabel(c, stacked);
        terminalName(c, name);
        terminalDetail(c, localized(locale, "Directory to start the terminal in.", "启动终端时使用的工作目录。"));
        if (directory == .always) terminalDetail(c, directory.always);
        label.end();
        if (terminalSelect(c, "terminal-directory", name, &directory_labels, directory_index, custom, width).picked) |index|
            self.requested = .{ .terminal = .{ .working_directory = directories[index] } };
    }
    if (drawTerminalJsonRow(
        c,
        locale,
        stacked,
        localized(locale, "Environment variables", "环境变量"),
        localized(locale, "Key-value pairs to add to the terminal environment.", "添加到终端环境中的键值对。"),
        null,
        "edit-terminal-env",
        localized(locale, "Edit in settings.json: Environment variables", "在 settings.json 中编辑：环境变量"),
    )) self.requested = .{ .edit_terminal_json = {} };
    return shell.id;
}

fn drawTerminalFont(self: *Page, c: *ui.Context, locale: i18n.Locale, width: f32, stacked: bool) ui.Id {
    const Terminal = settings.Terminal;
    const size = self.terminal_settings.font_size orelse self.terminal_buffer_font_size;
    const m = c.theme.controls;
    {
        const row = terminalRow(c, stacked);
        defer row.end();
        {
            const label = terminalLabel(c, stacked);
            defer label.end();
            const title = ui.div(c).row().itemsCenter().gap(m.inset);
            terminalName(c, localized(locale, "Font size", "字号"));
            if (ui.iconButton(c, "terminal-font-reset", localized(locale, "Reset terminal font size", "重置终端字号"), .undo, .{
                .size = 18,
                .disabled = self.terminal_settings.font_size == null,
            }).clicked) self.requested = .{ .terminal = .{ .font_size = null } };
            title.end();
            terminalDetail(c, localized(locale, "Terminal text size. Defaults to the buffer font size.", "终端文本的字号。未设置时使用缓冲区字号。"));
        }
        const stepper = ui.div(c).row().itemsCenter().shrink(0).rounded(c.theme.radius).bg(c.theme.surface).border(c.theme.border, m.stroke);
        defer stepper.end();
        const button_size = terminal_control_height;
        if (ui.iconButton(c, "terminal-font-decrease", localized(locale, "Decrease terminal font size", "减小终端字号"), .minus, .{
            .size = button_size,
            .disabled = size <= Terminal.min_font_size,
        }).clicked) self.requested = .{ .terminal = .{ .font_size = std.math.clamp(size - 1, Terminal.min_font_size, Terminal.max_font_size) } };
        ui.div(c).w(m.stroke).h(button_size).bg(c.theme.border).end();
        const value = ui.div(c).w(62).center();
        ui.textf(c, .{}, "{d:.2}", .{size});
        value.end();
        ui.div(c).w(m.stroke).h(button_size).bg(c.theme.border).end();
        if (ui.iconButton(c, "terminal-font-increase", localized(locale, "Increase terminal font size", "增大终端字号"), .plus, .{
            .size = button_size,
            .disabled = size >= Terminal.max_font_size,
        }).clicked) self.requested = .{ .terminal = .{ .font_size = std.math.clamp(size + 1, Terminal.min_font_size, Terminal.max_font_size) } };
    }
    const trigger = blk: {
        const row = terminalRow(c, stacked);
        defer row.end();
        {
            const label = terminalLabel(c, stacked);
            defer label.end();
            const title = ui.div(c).row().itemsCenter().gap(m.inset);
            terminalName(c, localized(locale, "Font family", "字体族"));
            if (ui.iconButton(c, "terminal-font-family-reset", localized(locale, "Reset font family", "重置字体族"), .undo, .{
                .size = 18,
                .disabled = self.terminal_settings.font_family == null,
            }).clicked) self.requested = .{ .terminal = .{ .font_family = null } };
            title.end();
            terminalDetail(c, localized(locale, "Terminal font family. Defaults to the buffer font family.", "终端文本的字体族。未设置时使用缓冲区字体族。"));
        }
        const family = self.terminal_font.family orelse "Consolas";
        const family_width = terminalValueWidth(c, family, width);
        c.key("terminal-font-family");
        const button = ui.div(c).row().size(family_width, terminal_control_height).shrink(0).px(8).gap(m.inset).itemsCenter()
            .rounded(c.theme.radius).bg(c.theme.surface).clip();
        defer button.end();
        const hit = button.interact(.{ .name = localized(locale, "Terminal font family", "终端字体族") });
        c.node(button.index).semantic = .{ .button = .{} };
        _ = button.border(if (hit.focused) c.theme.focus else c.theme.border, if (hit.focused) m.focus_width else m.stroke);
        if (hit.hovered) _ = button.bg(c.theme.surface_hover);
        const name = ui.div(c).grow(1).shrink(1).clip();
        ui.text(c, family, .{ .truncate = true });
        name.end();
        ui.icon(c, .chevrons, null);
        break :blk hit;
    };
    if (trigger.clicked) self.terminal_font_picker.open = true;
    if (self.terminal_font_picker.draw(c, locale, self.terminal_families)) |family|
        self.requested = .{ .terminal = .{ .font_family = family } };

    const fallback = if (self.terminal_font.fallbacks.len != 0)
        std.mem.join(c.alloc(), ", ", self.terminal_font.fallbacks) catch @panic("terminal font settings: out of memory")
    else
        null;
    if (drawTerminalJsonRow(
        c,
        locale,
        stacked,
        localized(locale, "Fallback fonts", "后备字体"),
        localized(locale, "Terminal fallback fonts. Defaults to the buffer fallback list.", "终端文本的后备字体。未设置时使用缓冲区后备字体。"),
        fallback,
        "edit-terminal-fallbacks",
        localized(locale, "Edit in settings.json: Fallback fonts", "在 settings.json 中编辑：后备字体"),
    )) self.requested = .{ .edit_terminal_json = {} };
    return trigger.id;
}

fn terminalSelect(c: *ui.Context, key: []const u8, name: []const u8, choices: []const []const u8, selected: ?usize, placeholder: []const u8, width: f32) ui.SelectResponse {
    const value = if (selected) |index| choices[index] else placeholder;
    return ui.select(c, name, choices, selected, .{
        .key = key,
        .width = terminalValueWidth(c, value, width),
        .menu_width = width,
        .placeholder = placeholder,
        .compact = true,
        .height = terminal_control_height,
    });
}

fn terminalValueWidth(c: *ui.Context, value: []const u8, max_width: f32) f32 {
    const m = c.theme.controls;
    return @min(max_width, @ceil(c.text.width(value, .{ .size = c.theme.font_size })) + m.icon_size + m.inset + 16);
}

fn terminalRow(c: *ui.Context, stacked: bool) ui.Div {
    // 74 px plus the divider on one-line descriptions; grow for wrapping or stacked controls.
    ui.divider(c);
    const m = c.theme.controls;
    const row = ui.div(c).wFull().minH(terminal_row_height).py(12).gap(m.gap).shrink(0);
    return if (stacked) row.itemsEnd() else row.row().itemsCenter();
}

fn terminalLabel(c: *ui.Context, stacked: bool) ui.Div {
    const label = ui.div(c).gap(2);
    return if (stacked) label.wFull() else label.grow(1).shrink(1);
}

fn terminalName(c: *ui.Context, text: []const u8) void {
    ui.text(c, text, .{ .truncate = true });
}

fn terminalDetail(c: *ui.Context, text: []const u8) void {
    ui.text(c, text, .{ .wrap = true, .color = c.theme.muted, .size = c.theme.font_size * (6.0 / 7.0) });
}

fn drawTerminalJsonRow(c: *ui.Context, locale: i18n.Locale, stacked: bool, name: []const u8, description: []const u8, detail: ?[]const u8, key: []const u8, accessible_name: []const u8) bool {
    const row = terminalRow(c, stacked);
    defer row.end();
    const label = terminalLabel(c, stacked);
    terminalName(c, name);
    terminalDetail(c, description);
    if (detail) |value| terminalDetail(c, value);
    label.end();
    return ui.button(c, localized(locale, "Edit in settings.json", "在 settings.json 中编辑"), .{
        .key = key,
        .accessible_name = accessible_name,
        .height = terminal_control_height,
        .pad_x = 12,
        .truncate = true,
    }).clicked;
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
