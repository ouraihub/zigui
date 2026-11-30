//! Terminal settings page: shared row geometry, localized controls, and change intents.
const std = @import("std");
const ui = @import("zigui_ui");
const i18n = @import("autocode_i18n");
const settings = @import("autocode_settings_contract");
const nav = @import("settings_nav.zig");
const Page = @import("settings_page.zig").Page;
const localized = @import("settings_content.zig").localized;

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
    c.theme.controls.toggle_height = 20;
    const gutter = @min(terminal_gutter, @max(0, page_width / 12));
    _ = page.px(gutter).gap(24);
    c.node(page.index).style.padding.top = 24;
    const header = drawTerminalHeader(self, c, locale);

    const body = ui.div(c).wFull().h(0).grow(1).scrollY();
    c.node(body.index).name = localized(locale, "Terminal preferences", "终端设置内容");
    c.node(body.index).semantic = .group;
    defer body.end();
    drawTerminalTitle(c, locale, entry);
    if (self.terminal_save_failed)
        ui.text(c, localized(locale, "Could not save or reload terminal settings.", "无法保存或重新加载终端设置。"), .{ .color = c.theme.muted, .wrap = true });
    const content = entry.content();
    const available = @max(0, page_width - 2 * gutter);
    const stacked = available < 26 * c.theme.font_size;
    const width = @min(240, if (stacked) available else available / 2);
    var first: ?ui.Id = null;
    if (terminalGroup(c, locale, content, .terminal_environment, .{ .en = "Environment", .zh = "环境" }, false)) {
        first = drawTerminalEnvironment(self, c, locale, width, stacked);
    }
    if (terminalGroup(c, locale, content, .terminal_font, .{ .en = "Font", .zh = "字体" }, true)) {
        const font = drawTerminalFont(self, c, locale, width, stacked);
        first = first orelse font;
    }
    drawTerminalOptions(self, c, locale, content, stacked, width);
    ui.divider(c);
    ui.div(c).h(12).shrink(0).end();
    return first orelse header;
}

fn drawTerminalHeader(self: *Page, c: *ui.Context, locale: i18n.Locale) ui.Id {
    const bar = ui.div(c).row().wFull().h(22).shrink(0).itemsCenter().gap(8);
    defer bar.end();
    const badge = ui.div(c).row().hFull().px(4).center().rounded(c.theme.radius).bg(c.theme.surface_pressed);
    ui.text(c, localized(locale, "User", "用户"), .{ .color = c.theme.accent });
    badge.end();
    const name = ui.div(c).grow(1).shrink(1).clip();
    ui.text(c, "autocode", .{ .truncate = true });
    name.end();
    const reload_name = localized(locale, "Reload terminal settings from JSON", "从 JSON 重新加载终端设置");
    const reload = ui.iconButton(c, "reload-terminal-json", reload_name, .refresh, .{ .size = 22 });
    if (reload.clicked) self.requested = .{ .reload_terminal_json = {} };
    ui.tooltip(c, reload.id, reload_name);
    const edit = ui.div(c).row();
    defer edit.end();
    if (ui.button(c, localized(locale, "Edit in settings.json", "在 settings.json 中编辑"), .{
        .key = "edit-terminal-json",
        .height = 22,
        .truncate = true,
    }).clicked) self.requested = .{ .edit_terminal_json = {} };
    return c.node(c.node(edit.index).first_child).id;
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

fn terminalGroup(c: *ui.Context, locale: i18n.Locale, content: nav.Content, group: nav.Content, title: nav.Title, spaced: bool) bool {
    if (content != .terminal) return content == group;
    if (spaced) ui.div(c).h(21).shrink(0).end();
    terminalSection(c, title.text(locale));
    return true;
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
    jsonOption(self, c, locale, stacked, "detect_venv", .{ .en = "Detect Virtual Environment", .zh = "检测虚拟环境" }, .{
        .en = "Opt in with terminal.detect_venv: {\"on\":{}} to activate a Python environment in the working directory.",
        .zh = "默认关闭。将 terminal.detect_venv 设为 {\"on\":{}} 后，检测并启用工作目录中的 Python 虚拟环境。",
    });
    return shell.id;
}

fn drawTerminalFont(self: *Page, c: *ui.Context, locale: i18n.Locale, width: f32, stacked: bool) ui.Id {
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
        if (terminalStepper(self, c, locale, "font_size", localized(locale, "terminal font size", "终端字号"), size, 1, Terminal.min_font_size, Terminal.max_font_size, "{d:.2}")) |next|
            self.requested = .{ .terminal = .{ .font_size = next } };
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
    numberOption(self, c, locale, stacked, .font_weight, .{ .en = "Font Weight", .zh = "字重" }, .{
        .en = "Terminal font weight in CSS units (100–900).",
        .zh = "终端文本的字重，以 CSS 字重单位表示（100–900）。",
    }, 100, 900, 100, "{d:.0}");
    jsonOption(self, c, locale, stacked, "font_features", .{ .en = "Font Features", .zh = "字体特性" }, .{
        .en = "OpenType features for terminal text.",
        .zh = "终端文本的 OpenType 字体特性。",
    });
    return trigger.id;
}

const Terminal = settings.Terminal;
const ChangeTag = std.meta.Tag(Terminal.Change);

fn drawTerminalOptions(self: *Page, c: *ui.Context, locale: i18n.Locale, content: nav.Content, stacked: bool, width: f32) void {
    if (terminalGroup(c, locale, content, .terminal_display, .{ .en = "Display Settings", .zh = "显示设置" }, true)) {
        jsonOption(self, c, locale, stacked, "line_height", .{ .en = "Line Height", .zh = "行高" }, .{ .en = "Line height for terminal text.", .zh = "终端文本的行高。" });
        enumOption(self, c, locale, stacked, width, .cursor_shape, .{ .en = "Cursor Shape", .zh = "光标形状" }, .{ .en = "Default terminal cursor shape.", .zh = "终端的默认光标形状。" }, &.{
            .{ .en = "Block", .zh = "方块" },
            .{ .en = "Underline", .zh = "下划线" },
            .{ .en = "Bar", .zh = "竖线" },
            .{ .en = "Hollow", .zh = "空心" },
        });
        enumOption(self, c, locale, stacked, width, .blinking, .{ .en = "Cursor Blinking", .zh = "光标闪烁" }, .{ .en = "Controls when the terminal cursor blinks.", .zh = "设置终端光标的闪烁行为。" }, &.{
            .{ .en = "Terminal Controlled", .zh = "由终端控制" },
            .{ .en = "Off", .zh = "关" },
            .{ .en = "On", .zh = "开" },
        });
        enumOption(self, c, locale, stacked, width, .alternate_scroll, .{ .en = "Alternate Scroll", .zh = "备用滚动" }, .{
            .en = "Send arrow keys for wheel scrolling in alternate-screen apps such as Vim.",
            .zh = "在 Vim 等备用屏幕应用中将滚轮滚动转换为方向键。",
        }, &.{ .{ .en = "On", .zh = "开" }, .{ .en = "Off", .zh = "关" } });
        numberOption(self, c, locale, stacked, .minimum_contrast, .{ .en = "Minimum Contrast", .zh = "最低对比度" }, .{
            .en = "Minimum APCA contrast between foreground and background (0–106).",
            .zh = "前景色与背景色之间的最低 APCA 感知对比度（0–106）。",
        }, 0, 106, 1, "{d:.0}");
    }
    if (terminalGroup(c, locale, content, .terminal_behavior, .{ .en = "Behavior Settings", .zh = "行为设置" }, true)) {
        toggleOption(self, c, locale, stacked, .option_as_meta, .{ .en = "Alt as Meta", .zh = "Alt 键用作 Meta 键" }, .{
            .en = "Send Alt plus printable keys as Meta on Windows. AltGr and IME input are unaffected.",
            .zh = "在 Windows 上将 Alt 加可打印键发送为 Meta，不影响 AltGr 和输入法。",
        });
        toggleOption(self, c, locale, stacked, .copy_on_select, .{ .en = "Copy on Select", .zh = "选中即复制" }, .{ .en = "Automatically copy selected terminal text to the clipboard.", .zh = "在终端中选中文本时自动复制到系统剪贴板。" });
        toggleOption(self, c, locale, stacked, .keep_selection_on_copy, .{ .en = "Keep Selection on Copy", .zh = "复制后保留选区" }, .{ .en = "Keep the selection after copying text.", .zh = "将文本复制到剪贴板后保留选区。" });
        toggleOption(self, c, locale, stacked, .open_links_in_mouse_mode, .{ .en = "Open Links in Mouse Mode", .zh = "在鼠标模式下打开链接" }, .{
            .en = "Ctrl-click opens web links even during mouse reporting. If disabled, use Ctrl+Shift-click instead.",
            .zh = "应用启用鼠标报告时，Ctrl 单击仍可打开网页链接。关闭后改用 Ctrl+Shift 单击。",
        });
        enumOption(self, c, locale, stacked, width, .bell, .{ .en = "Audible Bell", .zh = "响铃声音" }, .{ .en = "Play a system sound on BEL (0x07).", .zh = "输出 BEL 字符（0x07）时播放系统提示音。" }, &.{ .{ .en = "Off", .zh = "关" }, .{ .en = "System", .zh = "系统" } });
    }
    if (terminalGroup(c, locale, content, .terminal_layout, .{ .en = "Layout Settings", .zh = "布局设置" }, true)) {
        numberOption(self, c, locale, stacked, .default_width, .{ .en = "Default Width", .zh = "默认宽度" }, .{ .en = "Default width of the left or right terminal dock (pixels).", .zh = "终端停靠在左侧或右侧时的默认宽度（像素）。" }, Terminal.min_dock_extent, Terminal.max_dock_extent, 10, "{d:.0}");
        numberOption(self, c, locale, stacked, .default_height, .{ .en = "Default Height", .zh = "默认高度" }, .{ .en = "Default height of the bottom terminal dock (pixels).", .zh = "终端停靠在底部时的默认高度（像素）。" }, 108, Terminal.max_dock_extent, 10, "{d:.0}");
        enumOption(self, c, locale, stacked, width, .dock, .{ .en = "Dock Position", .zh = "停靠位置" }, .{ .en = "Where to dock the terminal.", .zh = "终端在工作台中的停靠位置。" }, &.{ .{ .en = "Bottom", .zh = "底部" }, .{ .en = "Left", .zh = "左侧" }, .{ .en = "Right", .zh = "右侧" } });
    }
    if (terminalGroup(c, locale, content, .terminal_advanced, .{ .en = "Advanced Settings", .zh = "高级设置" }, true)) {
        numberOption(self, c, locale, stacked, .max_scroll_history_lines, .{ .en = "Max Scroll History Lines", .zh = "最大回滚历史行数" }, .{ .en = "Lines to retain (max 100,000; 0 disables history).", .zh = "回滚历史中保留的最大行数（最多 100,000；0 表示禁用）。" }, 0, Terminal.max_history, 1000, "{d:.0}");
        numberOption(self, c, locale, stacked, .scroll_multiplier, .{ .en = "Scroll Multiplier", .zh = "滚动倍数" }, .{ .en = "Multiplier for scrolling with the mouse wheel.", .zh = "在终端中使用鼠标滚轮滚动的倍数。" }, 0.1, Terminal.max_scroll_multiplier, 0.1, "{d:.2}");
    }
    if (terminalGroup(c, locale, content, .terminal_toolbar, .{ .en = "Toolbar", .zh = "工具栏" }, true)) {
        toggleOption(self, c, locale, stacked, .breadcrumbs, .{ .en = "Breadcrumbs", .zh = "面包屑导航" }, .{ .en = "Show the terminal title in its toolbar.", .zh = "在终端面板的面包屑导航中显示终端标题。" });
    }
    if (terminalGroup(c, locale, content, .terminal_scrollbar, .{ .en = "Scrollbar", .zh = "滚动条" }, true)) {
        enumOption(self, c, locale, stacked, width, .scrollbar, .{ .en = "Show Scrollbar", .zh = "显示滚动条" }, .{ .en = "When to show the terminal scrollbar.", .zh = "何时在终端中显示滚动条。" }, &.{ .{ .en = "Auto", .zh = "自动" }, .{ .en = "System", .zh = "跟随系统" }, .{ .en = "Always", .zh = "始终" }, .{ .en = "Never", .zh = "从不" } });
    }
}

fn jsonOption(self: *Page, c: *ui.Context, locale: i18n.Locale, stacked: bool, key: []const u8, name: nav.Title, description: nav.Title) void {
    const title = name.text(locale);
    const accessible = frameFormat(c, "{s}: {s}", .{ localized(locale, "Edit in settings.json", "在 settings.json 中编辑"), title });
    if (drawTerminalJsonRow(c, locale, stacked, title, description.text(locale), null, key, accessible)) self.requested = .{ .edit_terminal_json = {} };
}

fn optionRow(c: *ui.Context, locale: i18n.Locale, stacked: bool, name: nav.Title, description: nav.Title) ui.Div {
    const row = terminalRow(c, stacked);
    const label = terminalLabel(c, stacked);
    terminalName(c, name.text(locale));
    terminalDetail(c, description.text(locale));
    label.end();
    return row;
}

fn enumOption(self: *Page, c: *ui.Context, locale: i18n.Locale, stacked: bool, width: f32, comptime tag: ChangeTag, name: nav.Title, description: nav.Title, comptime choices: []const nav.Title) void {
    const key = @tagName(tag);
    const current = @field(self.terminal_settings, key);
    const values = std.meta.tags(@TypeOf(current));
    comptime std.debug.assert(choices.len == values.len);
    const row = optionRow(c, locale, stacked, name, description);
    defer row.end();
    var labels: [choices.len][]const u8 = undefined;
    for (choices, &labels) |choice, *label| label.* = choice.text(locale);
    if (terminalSelect(c, key, name.text(locale), &labels, @intCast(@backingInt(current)), "", width).picked) |index|
        self.requested = .{ .terminal = @unionInit(Terminal.Change, key, values[index]) };
}

fn toggleOption(self: *Page, c: *ui.Context, locale: i18n.Locale, stacked: bool, comptime tag: ChangeTag, name: nav.Title, description: nav.Title) void {
    const row = optionRow(c, locale, stacked, name, description);
    defer row.end();
    const key = @tagName(tag);
    var checked = @field(self.terminal_settings, key);
    if (ui.toggleStyled(c, name.text(locale), &checked, .{ .key = key, .show_label = false, .track_width = 32 }).clicked)
        self.requested = .{ .terminal = @unionInit(Terminal.Change, key, checked) };
}

fn numberOption(self: *Page, c: *ui.Context, locale: i18n.Locale, stacked: bool, comptime tag: ChangeTag, name: nav.Title, description: nav.Title, min: f32, max: f32, step: f32, comptime fmt: []const u8) void {
    const row = optionRow(c, locale, stacked, name, description);
    defer row.end();
    const key = @tagName(tag);
    const value = @field(self.terminal_settings, key);
    const T = @TypeOf(value);
    if (terminalStepper(self, c, locale, key, name.text(locale), if (T == f32) value else @floatFromInt(value), step, min, max, fmt)) |next|
        self.requested = .{ .terminal = @unionInit(Terminal.Change, key, if (T == f32) next else @as(T, @intFromFloat(next))) };
}

fn terminalStepper(self: *Page, c: *ui.Context, locale: i18n.Locale, key: []const u8, name: []const u8, value: f32, step: f32, min: f32, max: f32, comptime fmt: []const u8) ?f32 {
    const m = c.theme.controls;
    c.key(key);
    const stepper = ui.div(c).row().itemsCenter().shrink(0).rounded(c.theme.radius).bg(c.theme.surface).border(c.theme.border, m.stroke);
    defer stepper.end();
    const h = terminal_control_height;
    const decrease = frameFormat(c, "{s}{s}", .{ localized(locale, "Decrease ", "减小"), name });
    const increase = frameFormat(c, "{s}{s}", .{ localized(locale, "Increase ", "增大"), name });
    const minus = ui.iconButton(c, "decrease", decrease, .minus, .{ .size = h, .disabled = value <= min });
    ui.div(c).w(m.stroke).h(h).bg(c.theme.border).end();
    const field = ui.div(c).w(62).h(h).center();
    const edit_name = frameFormat(c, "{s}{s}", .{ localized(locale, "Edit ", "编辑"), name });
    var edited: ?f32 = null;
    const draft = if (self.terminal_number) |*draft| if (std.mem.eql(u8, draft.key, key)) draft else null else null;
    if (draft) |current| {
        const edit = ui.textField(c, edit_name, &current.buffer, .{ .key = "number", .inset = true, .padding = 2 });
        const focused = c.focus == edit.id;
        if (edit.submitted) {
            const n = std.fmt.parseFloat(f32, current.buffer.text()) catch std.math.nan(f32);
            const integer = comptime std.mem.eql(u8, fmt, "{d:.0}");
            if (n >= min and n <= max and (!integer or n == @trunc(n))) edited = n;
        }
        if (edited != null or !focused or (!edit.composing and c.input.keyPressed(.escape, .{}))) {
            current.buffer.deinit();
            self.terminal_number = null;
            c.changed = true;
        }
    } else {
        const shown = frameFormat(c, fmt, .{value});
        if (ui.button(c, shown, .{ .key = "number", .accessible_name = edit_name, .variant = .ghost, .height = h, .pad_x = 0, .truncate = true }).clicked) {
            if (self.terminal_number) |*other| other.buffer.deinit();
            self.terminal_number = .{ .key = key, .buffer = .init(c.gpa) };
            self.terminal_number.?.buffer.setText(shown) catch @panic("terminal settings: out of memory");
        }
    }
    field.end();
    ui.div(c).w(m.stroke).h(h).bg(c.theme.border).end();
    const plus = ui.iconButton(c, "increase", increase, .plus, .{ .size = h, .disabled = value >= max });
    if (minus.clicked) return @max(min, value - step);
    if (plus.clicked) return @min(max, value + step);
    return edited;
}

fn frameFormat(c: *ui.Context, comptime format: []const u8, args: anytype) []const u8 {
    return std.fmt.allocPrint(c.alloc(), format, args) catch @panic("terminal settings: out of memory");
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
    const action = ui.div(c).row().shrink(0);
    defer action.end();
    return ui.button(c, localized(locale, "Edit in settings.json", "在 settings.json 中编辑"), .{
        .key = key,
        .accessible_name = accessible_name,
        .height = terminal_control_height,
        .pad_x = 12,
        .truncate = true,
    }).clicked;
}
