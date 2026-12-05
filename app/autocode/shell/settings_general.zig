//! General settings: user preferences, project trust, recovery, profiles and updates.
const std = @import("std");
const ui = @import("zigui_ui");
const Locale = @import("autocode_i18n").Locale;
const General = @import("autocode_settings_contract").General;
const nav = @import("settings_nav.zig");
const Page = @import("settings_page.zig").Page;
const rows = @import("settings_rows.zig");
const tr = @import("settings_content.zig").localized;
const Tag = std.meta.Tag(General.Change);

pub fn draw(self: *Page, c: *ui.Context, locale: Locale, page: ui.Div, entry: nav.Entry, width: f32) ui.Id {
    const theme = c.theme;
    defer c.theme = theme;
    const layout = rows.setup(c, page, width);
    const header = rows.header(c, locale, tr(locale, "Reload settings from JSON", "从 JSON 重新加载设置"));
    if (header.edit) self.requested = .edit_terminal_json;
    if (header.reload) self.requested = .reload_terminal_json;
    const body = rows.body(c, locale, entry, tr(locale, "General preferences", "常规设置内容"));
    defer body.end();
    if (self.general_save_failed or self.terminal_save_failed) rows.detail(c, tr(locale, "Could not save or reload settings.", "无法保存或重新加载设置。"));
    const content = entry.content();
    const grid: Grid = .{ .page = self, .c = c, .locale = locale, .stacked = layout.stacked, .width = layout.width };
    if (rows.group(c, locale, content, .general, .general_settings, .{ .en = "General Settings", .zh = "常规设置" }, false)) {
        grid.toggle(.accessible_mode, .{ .en = "Accessible Mode", .zh = "无障碍模式" }, .{ .en = "Keep navigation controls visible and keyboard-reachable.", .zh = "让导航控件保持可见，并可通过键盘访问。" });
        grid.select(.when_closing_with_no_tabs, .{ .en = "When Closing With No Tabs", .zh = "没有标签页时关闭" }, .{ .en = "What Close Active Item does when no document tab is open.", .zh = "没有文档标签页时，执行“关闭当前项”的行为。" }, &.{
            .{ .en = "Keep Window Open", .zh = "保持窗口打开" },
            .{ .en = "Platform Default", .zh = "平台默认" },
            .{ .en = "Close Window", .zh = "关闭窗口" },
        });
        grid.select(.on_last_window_closed, .{ .en = "On Last Window Closed", .zh = "关闭最后一个窗口时" }, .{ .en = "On Windows, both options exit the application.", .zh = "在 Windows 上，两项都会在关闭最后一个窗口时退出应用。" }, &.{
            .{ .en = "Platform Default", .zh = "平台默认" },
            .{ .en = "Quit Application", .zh = "退出应用" },
        });
        grid.toggle(.use_system_path_prompts, .{ .en = "Use System Path Prompts", .zh = "使用系统路径对话框" }, .{ .en = "Use native dialogs instead of the in-app path form.", .zh = "使用系统原生对话框，而不是应用内路径输入框。" });
        grid.toggle(.use_system_prompts, .{ .en = "Use System Prompts", .zh = "使用系统对话框" }, .{ .en = "Use native dialogs for project confirmations.", .zh = "使用系统原生对话框确认项目操作。" });
        grid.toggle(.redact_private_values, .{ .en = "Redact Private Values", .zh = "隐藏私密值" }, .{ .en = "Hide private file contents in previews and search results when enabled.", .zh = "开启后，预览和搜索结果不显示私密文件的内容。" });
        grid.json("private_files", .{ .en = "Private Files", .zh = "私密文件" }, .{ .en = "Glob patterns used to identify private files.", .zh = "用于识别私密文件的路径 Glob 模式。" });
        grid.select(.log_level, .{ .en = "Log Level", .zh = "日志级别" }, .{ .en = "Applies on next launch. Debug adds diagnostic records.", .zh = "下次启动生效。Debug 会增加诊断记录。" }, &.{
            .{ .en = "Info", .zh = "信息" },
            .{ .en = "Debug", .zh = "调试" },
        });
        grid.select(.cli_default_open_behavior, .{ .en = "CLI Default Open Behavior", .zh = "命令行默认打开方式" }, .{ .en = "Where autocode <path> opens a path when no window flag is supplied.", .zh = "未指定窗口参数时，autocode <path> 打开路径的位置。" }, &open_choices);
        grid.toggle(.reveal_if_open, .{ .en = "Reveal If Open", .zh = "已打开时直接显示" }, .{ .en = "Reuse the open document without reloading it.", .zh = "直接显示已打开的文档，不重新加载。" });
        grid.select(.default_open_behavior, .{ .en = "Default Open Behavior", .zh = "默认打开方式" }, .{ .en = "Where projects opened from the interface appear.", .zh = "从界面打开项目时使用的窗口。" }, &open_choices);
    }
    if (rows.group(c, locale, content, .general, .general_security, .{ .en = "Security", .zh = "安全" }, true)) {
        grid.toggle(.trust_all_worktrees, .{ .en = "Trust All Projects By Default", .zh = "默认信任所有项目" }, .{ .en = "Allow project-scoped tools without approving each new folder. Enable only for projects you trust.", .zh = "无需逐个批准新项目即可使用项目工具。仅在信任这些项目时启用。" });
    }
    if (rows.group(c, locale, content, .general, .general_recovery, .{ .en = "Workspace Restoration", .zh = "工作区恢复" }, true)) {
        grid.toggle(.restore_unsaved_buffers, .{ .en = "Restore Unsaved Buffers", .zh = "恢复未保存的缓冲区" }, .{ .en = "Recover unsaved text on restart, excluding private files.", .zh = "重启后恢复未保存的文本，不记录私密文件。" });
        grid.select(.restore_on_startup, .{ .en = "Restore On Startup", .zh = "启动时恢复" }, .{ .en = "Choose what opens when Autocode starts with no path.", .zh = "未指定路径启动 Autocode 时，选择要恢复的内容。" }, &.{
            .{ .en = "Last Session", .zh = "上次的会话" },
            .{ .en = "Last Workspace", .zh = "上次的工作区" },
            .{ .en = "Empty Tab", .zh = "空标签页" },
            .{ .en = "Launchpad", .zh = "最近项目" },
        });
    }
    if (rows.group(c, locale, content, .general, .general_profiles, .{ .en = "Scoped Settings", .zh = "作用域设置" }, true)) {
        grid.json("profiles", .{ .en = "Settings Profiles", .zh = "设置配置文件" }, .{ .en = "Define named profiles in settings.json and apply one temporarily in this window.", .zh = "在 settings.json 中定义命名配置，并在当前窗口临时应用。" });
        if (self.general_profiles.len != 0) {
            const row = grid.row(.{ .en = "Active Profile", .zh = "当前配置文件" }, .{ .en = "Choose User Settings to remove the profile override.", .zh = "选择“用户设置”即可取消配置文件覆盖。" });
            defer row.end();
            const choices = c.alloc().alloc([]const u8, self.general_profiles.len + 1) catch @panic("settings profiles: out of memory");
            choices[0] = tr(locale, "User Settings", "用户设置");
            @memcpy(choices[1..], self.general_profiles);
            var selected: usize = 0;
            if (self.general_profile) |name| for (choices[1..], 1..) |choice, index| {
                if (std.mem.eql(u8, choice, name)) {
                    selected = index;
                    break;
                }
            };
            const pick = rows.select(c, "active-profile", tr(locale, "Active Profile", "当前配置文件"), choices, selected, "", layout.width);
            if (pick.picked) |index| self.requested = .{ .settings_profile = if (index == 0) null else self.general_profiles[index - 1] };
        }
    }
    if (rows.group(c, locale, content, .general, .general_update, .{ .en = "Auto Update", .zh = "自动更新" }, true)) {
        grid.toggle(.auto_update, .{ .en = "Auto Update", .zh = "自动更新" }, .{ .en = "Automatically check the official release feed; never install automatically.", .zh = "自动检查官方发布，不会自动安装。" });
        if (self.update_status) |status| rows.detail(c, status);
    }
    ui.divider(c);
    ui.div(c).h(12).shrink(0).end();
    return header.id;
}

const open_choices: [2]nav.Title = .{ .{ .en = "Add to Existing Window", .zh = "添加到现有窗口" }, .{ .en = "Open a New Window", .zh = "打开新窗口" } };

const Grid = struct {
    page: *Page,
    c: *ui.Context,
    locale: Locale,
    stacked: bool,
    width: f32,

    fn row(self: Grid, label: nav.Title, description: nav.Title) ui.Div {
        const box = rows.row(self.c, self.stacked);
        const text = rows.label(self.c, self.stacked);
        rows.name(self.c, label.text(self.locale));
        rows.detail(self.c, description.text(self.locale));
        text.end();
        return box;
    }

    fn toggle(self: Grid, comptime tag: Tag, label: nav.Title, description: nav.Title) void {
        const box = self.row(label, description);
        defer box.end();
        const key = @tagName(tag);
        var value = @field(self.page.general_settings, key);
        if (ui.toggleStyled(self.c, label.text(self.locale), &value, .{ .key = key, .show_label = false, .track_width = 32 }).clicked)
            self.page.requested = .{ .general = @unionInit(General.Change, key, value) };
    }

    fn select(self: Grid, comptime tag: Tag, label: nav.Title, description: nav.Title, comptime choices: []const nav.Title) void {
        const box = self.row(label, description);
        defer box.end();
        const key = @tagName(tag);
        const value = @field(self.page.general_settings, key);
        const values = std.meta.tags(@TypeOf(value));
        comptime std.debug.assert(values.len == choices.len);
        var labels: [choices.len][]const u8 = undefined;
        for (choices, &labels) |choice, *localized| localized.* = choice.text(self.locale);
        if (rows.select(self.c, key, label.text(self.locale), &labels, @intCast(@backingInt(value)), "", self.width).picked) |index|
            self.page.requested = .{ .general = @unionInit(General.Change, key, values[index]) };
    }

    fn json(self: Grid, key: []const u8, label: nav.Title, description: nav.Title) void {
        const name = label.text(self.locale);
        const accessible = self.c.alloc().print("{s}: {s}", .{ tr(self.locale, "Edit in settings.json", "在 settings.json 中编辑"), name }) catch @panic("settings: out of memory");
        if (rows.jsonRow(self.c, self.locale, self.stacked, name, description.text(self.locale), null, key, accessible)) self.page.requested = .edit_terminal_json;
    }
};
