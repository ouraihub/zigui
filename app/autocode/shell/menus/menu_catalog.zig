//! Windows menu ordering from Rust Autocode's app_menus.rs and default-windows.json.
const std = @import("std");
const i18n = @import("autocode_i18n");
pub const Command = enum {
    quit,
    open_file,
    open_folder,
    close_editor,
    close_project,
    save_as,
    close_window,
    sidebar,
    terminal,
    minimize,
    maximize_restore,
    select_theme,
    select_icon_theme,
    view_keymap,
    open_settings,
    open_extensions,
    go_back,
    go_forward,
    command_palette,
    go_to_file,
    go_to_line,
    find_document,
    find_project,
    project_panel,
    open_recent,
    reveal_file,
    copy_relative_path,
    open_coding_partners,
    open_model_services,
    debugger_panel,
    centered_layout,
    outline_panel,
    git_panel,
    /// Session-only editor font size, as Rust's non-persisting Increase/Decrease/ResetBufferFontSize.
    zoom_in,
    zoom_out,
    reset_zoom,
    reset_all_zoom,
    embedded_tasks,

    /// Stable action names used by persisted global/workspace keymaps.
    pub fn keymapAction(command: Command) []const u8 {
        return switch (command) {
            .quit => "workspace::Quit",
            .open_file => "workspace::Open",
            .open_folder => "workspace::OpenFolder",
            .close_editor => "pane::CloseActiveItem",
            .close_project => "workspace::CloseProject",
            .save_as => "workspace::SaveAs",
            .close_window => "workspace::CloseWindow",
            .sidebar => "workspace::ToggleLeftDock",
            .terminal => "terminal_panel::ToggleFocus",
            .minimize => "window::Minimize",
            .maximize_restore => "window::ToggleMaximize",
            .select_theme => "theme_selector::Toggle",
            .select_icon_theme => "icon_theme_selector::Toggle",
            .view_keymap => "command_palette::OpenKeymap",
            .open_settings => "workspace::OpenSettings",
            .open_extensions => "extensions::Open",
            .go_back => "workspace::GoBack",
            .go_forward => "workspace::GoForward",
            .command_palette => "command_palette::Toggle",
            .go_to_file => "workspace::OpenFile",
            .go_to_line => "editor::GoToLine",
            .find_document => "buffer_search::Deploy",
            .find_project => "project_search::Deploy",
            .project_panel => "project_panel::ToggleFocus",
            .open_recent => "workspace::OpenRecent",
            .reveal_file => "project_panel::RevealInProjectPanel",
            .copy_relative_path => "workspace::CopyRelativePath",
            .open_coding_partners => "assistant::Open",
            .open_model_services => "model_selector::Open",
            .debugger_panel => "debugger_panel::ToggleFocus",
            .centered_layout => "workspace::ToggleCenteredLayout",
            .outline_panel => "outline_panel::ToggleFocus",
            .git_panel => "git_panel::ToggleFocus",
            .zoom_in => "autocode::IncreaseBufferFontSize",
            .zoom_out => "autocode::DecreaseBufferFontSize",
            .reset_zoom => "autocode::ResetBufferFontSize",
            .reset_all_zoom => "autocode::ResetAllZoom",
            .embedded_tasks => "autocode::EmbeddedTasks",
        };
    }

    /// Resolves only the shell-owned action vocabulary. Unknown or parameterized
    /// actions intentionally remain inert at this trust boundary.
    pub fn fromKeymapAction(name: []const u8) ?Command {
        const aliases = [_]struct { []const u8, Command }{
            .{ "file_finder::Toggle", .go_to_file },
            .{ "autocode::Quit", .quit },
            .{ "workspace::OpenFiles", .open_file },
            .{ "autocode::OpenSettings", .open_settings },
            .{ "zed::OpenSettings", .open_settings },
            .{ "autocode::OpenKeymap", .view_keymap },
            .{ "zed::OpenKeymap", .view_keymap },
            .{ "go_to_line::Toggle", .go_to_line },
            .{ "projects::OpenRecent", .open_recent },
            .{ "terminal_panel::Toggle", .terminal },
        };
        for (aliases) |alias| if (std.mem.eql(u8, name, alias[0])) return alias[1];
        for (std.enums.values(Command)) |command| {
            if (std.mem.eql(u8, name, command.keymapAction())) return command;
        }
        return null;
    }

    pub fn label(command: Command) i18n.Message {
        return switch (command) {
            .quit => .menu_quit,
            .open_file => .open_file,
            .open_folder => .open_folder,
            .close_project => .close_project,
            .save_as => .save_as,
            .close_editor => .close_editor,
            .close_window => .close_window,
            .sidebar => .menu_left_dock,
            .terminal => .menu_bottom_dock,
            .minimize => .menu_minimize,
            .maximize_restore => .menu_maximize_restore,
            .select_theme => .select_theme,
            .select_icon_theme => .select_icon_theme,
            .view_keymap => .view_keymap,
            .open_settings => .open_settings,
            .open_extensions => .open_extensions,
            .go_back => .go_back,
            .go_forward => .go_forward,
            .command_palette => .command_palette,
            .go_to_file => .go_to_file,
            .go_to_line => .go_to_line,
            .find_document => .find_document,
            .find_project => .find_project,
            .project_panel => .project_panel,
            .open_recent => .open_recent,
            .reveal_file => .reveal_file,
            .copy_relative_path => .copy_relative_path,
            .open_coding_partners => .coding_partners,
            .open_model_services => .model_services,
            .debugger_panel => .debugger_panel,
            .centered_layout => .centered_layout,
            .outline_panel => .outline_panel,
            .git_panel => .git_panel,
            .zoom_in => .zoom_in,
            .zoom_out => .zoom_out,
            .reset_zoom => .reset_zoom,
            .reset_all_zoom => .reset_all_zoom,
            .embedded_tasks => .embedded_tasks,
        };
    }
};

pub const Item = struct {
    action: ?Command = null,
    names: ?[2][]const u8 = null,
    shortcut: []const u8 = "",

    pub fn title(self: Item, locale: i18n.Locale) []const u8 {
        if (self.names) |names| return names[if (locale == .en) 1 else 0];
        return locale.text(self.action.?.label());
    }
};

const rule: Item = .{};
fn run(action: Command, shortcut: []const u8) Item {
    return .{ .action = action, .shortcut = shortcut };
}
fn unavailable(zh: []const u8, en: []const u8, shortcut: []const u8) Item {
    return .{ .names = .{ zh, en }, .shortcut = shortcut };
}

pub const Group = enum(u8) {
    app,
    file,
    edit,
    selection,
    view,
    go,
    run_tasks,
    window,
    help,

    pub fn title(group: Group, locale: i18n.Locale) []const u8 {
        const names: [2][]const u8 = switch (group) {
            .app => .{ "autocode", "autocode" },
            .file => return locale.text(.menu_file),
            .edit => .{ "编辑", "Edit" },
            .selection => .{ "选区", "Selection" },
            .view => .{ "查看", "View" },
            .go => .{ "转到", "Go" },
            .run_tasks => .{ "运行", "Run" },
            .window => .{ "窗口", "Window" },
            .help => .{ "帮助", "Help" },
        };
        return names[if (locale == .en) 1 else 0];
    }

    pub fn items(group: Group) []const Item {
        return items_by_group[@backingInt(group)];
    }

    fn buildItems(comptime group: Group) []const Item {
        return switch (group) {
            .app => &.{
                unavailable("关于 autocode", "About autocode", ""),
                unavailable("检查更新", "Check for Updates", ""),
                rule,
                run(.open_settings, "Ctrl+,"),
                unavailable("打开设置文件", "Open Settings File", "Ctrl+Alt+,"),
                unavailable("打开项目设置", "Open Project Settings", ""),
                unavailable("打开项目设置文件", "Open Project Settings File", ""),
                unavailable("打开默认设置", "Open Default Settings", ""),
                rule,
                .{ .action = .view_keymap, .names = .{ "打开键位映射", "Open Keymap" }, .shortcut = "Ctrl+K Ctrl+S" },
                unavailable("打开键位映射文件", "Open Keymap File", ""),
                unavailable("打开默认快捷键", "Open Default Key Bindings", ""),
                rule,
                run(.select_theme, "Ctrl+K Ctrl+T"),
                run(.select_icon_theme, ""),
                rule,
                .{ .action = .open_extensions, .names = .{ "扩展", "Extensions" }, .shortcut = "Ctrl+Shift+X" },
                rule,
                run(.quit, "Ctrl+Q"),
            },
            .file => &.{
                unavailable("新建", "New", ""),
                unavailable("新建窗口", "New Window", "Ctrl+Shift+N"),
                rule,
                run(.open_file, "Ctrl+O"),
                run(.open_folder, "Ctrl+K Ctrl+O"),
                run(.open_recent, "Ctrl+R"),
                unavailable("打开远程项目…", "Open Remote…", "Ctrl+Alt+Shift+O"),
                rule,
                unavailable("将文件夹添加到项目…", "Add Folder to Project…", ""),
                rule,
                unavailable("保存", "Save", "Ctrl+S"),
                run(.save_as, "Ctrl+Shift+S"),
                unavailable("全部保存", "Save All", "Ctrl+K S"),
                rule,
                run(.close_editor, "Ctrl+W"),
                run(.copy_relative_path, ""),
                run(.close_project, ""),
                run(.close_window, "Ctrl+Shift+W"),
            },
            .edit => &.{
                unavailable("撤销", "Undo", "Ctrl+Z"),
                unavailable("重做", "Redo", "Ctrl+Y"),
                rule,
                unavailable("剪切", "Cut", "Ctrl+X"),
                unavailable("复制", "Copy", "Ctrl+C"),
                unavailable("复制并去除空白", "Copy and Trim", ""),
                unavailable("粘贴", "Paste", "Ctrl+V"),
                rule,
                run(.find_document, "Ctrl+F"),
                run(.find_project, "Ctrl+Shift+F"),
                rule,
                unavailable("切换行注释", "Toggle Line Comment", "Ctrl+/"),
            },
            .selection => &.{
                unavailable("全选", "Select All", "Ctrl+A"),
                unavailable("扩大选区", "Expand Selection", ""),
                unavailable("缩小选区", "Shrink Selection", ""),
                unavailable("选择下一个同级节点", "Select Next Sibling", ""),
                unavailable("选择上一个同级节点", "Select Previous Sibling", ""),
                rule,
                unavailable("在上方添加光标", "Add Cursor Above", ""),
                unavailable("在下方添加光标", "Add Cursor Below", ""),
                unavailable("选择下一个匹配项", "Select Next Occurrence", ""),
                unavailable("选择上一个匹配项", "Select Previous Occurrence", ""),
                unavailable("选择所有匹配项", "Select All Occurrences", ""),
                rule,
                unavailable("上移行", "Move Line Up", ""),
                unavailable("下移行", "Move Line Down", ""),
                unavailable("复制选区", "Duplicate Selection", ""),
            },
            .view => &.{
                run(.zoom_in, "Ctrl+="),
                run(.zoom_out, "Ctrl+-"),
                run(.reset_zoom, "Ctrl+0"),
                run(.reset_all_zoom, ""),
                rule,
                run(.sidebar, ""),
                unavailable("切换右侧栏", "Toggle Right Dock", ""),
                run(.terminal, ""),
                run(.centered_layout, ""),
                unavailable("切换所有侧栏", "Toggle All Docks", ""),
                unavailable("向上拆分", "Split Up", ""),
                unavailable("向下拆分", "Split Down", ""),
                unavailable("向左拆分", "Split Left", ""),
                unavailable("向右拆分", "Split Right", ""),
                rule,
                run(.project_panel, "Ctrl+Shift+E"),
                run(.reveal_file, ""),
                run(.outline_panel, ""),
                .{ .action = .terminal, .names = .{ "终端面板", "Terminal Panel" } },
                run(.debugger_panel, ""),
                run(.git_panel, ""),
                rule,
                unavailable("诊断", "Diagnostics", ""),
            },
            .go => &.{
                .{ .action = .go_back, .names = .{ "后退", "Back" }, .shortcut = "Alt+←" },
                .{ .action = .go_forward, .names = .{ "前进", "Forward" }, .shortcut = "Alt+→" },
                rule,
                run(.command_palette, "F1"),
                rule,
                run(.go_to_file, "Ctrl+P"),
                unavailable("转到编辑器中的符号…", "Go to Symbol in Editor…", ""),
                run(.go_to_line, "Ctrl+G"),
                rule,
                unavailable("转到定义", "Go to Definition", "F12"),
                unavailable("转到声明", "Go to Declaration", ""),
                unavailable("转到类型定义", "Go to Type Definition", ""),
                unavailable("查找所有引用", "Find All References", ""),
                unavailable("显示传入调用", "Show Incoming Calls", ""),
                unavailable("显示传出调用", "Show Outgoing Calls", ""),
                rule,
                unavailable("下一个问题", "Next Problem", "F8"),
                unavailable("上一个问题", "Previous Problem", "Shift+F8"),
            },
            .run_tasks => &.{
                unavailable("运行任务", "Spawn Task", ""),
                run(.embedded_tasks, ""),
                unavailable("启动调试器", "Start Debugger", "F4"),
                rule,
                unavailable("编辑 tasks.json…", "Edit tasks.json…", ""),
                unavailable("编辑 debug.json…", "Edit debug.json…", ""),
                rule,
                unavailable("继续", "Continue", "F5"),
                unavailable("单步跳过", "Step Over", "F10"),
                unavailable("单步进入", "Step Into", "F11"),
                unavailable("单步跳出", "Step Out", "Shift+F11"),
                rule,
                unavailable("切换断点", "Toggle Breakpoint", "F9"),
                unavailable("编辑断点", "Edit Breakpoint", ""),
                unavailable("清除所有断点", "Clear All Breakpoints", ""),
            },
            .window => &.{ run(.minimize, ""), run(.maximize_restore, "") },
            .help => &.{
                unavailable("查看本地发布说明", "View Release Notes Locally", ""),
                unavailable("查看依赖许可证", "View Dependency Licenses", ""),
                unavailable("显示欢迎页", "Show Welcome", ""),
            },
        };
    }
};

const group_values = @import("std").enums.values(Group);
const items_by_group: [group_values.len][]const Item = blk: {
    var entries: [group_values.len][]const Item = undefined;
    for (group_values, &entries) |group, *entry| entry.* = Group.buildItems(group);
    break :blk entries;
};

pub const max_items = blk: {
    var result: usize = 0;
    for (@import("std").enums.values(Group)) |group| result = @max(result, group.items().len);
    break :blk result;
};
