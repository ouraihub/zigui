//! Window & Layout settings, in reference page order.
const E = @import("editor_settings.zig");
const Field = E.Field;
const base = E.groups.len + E.language_tools.groups.len + E.search_files.groups.len;
const Group = enum { activity, status, title, tab_bar, tabs, preview, layout, window, modifiers, split };

pub const groups = [_]E.Title{
    title("Activity Bar", "活动栏"),
    title("Status Bar", "状态栏"),
    title("Title Bar", "标题栏"),
    title("Tab Bar", "标签栏"),
    title("Tab Settings", "标签页设置"),
    title("Preview Tabs", "预览标签页"),
    title("Layout", "布局"),
    title("Window", "窗口"),
    title("Pane Modifiers", "窗格修饰"),
    title("Pane Split Direction", "窗格拆分方向"),
};

pub const default_custom_button_layout = "close:minimize,maximize";
pub const WindowDecorations = enum { client, server };

pub const fields = [_]Field{
    toggle(.activity, "activity_bar.show", true, title("Show Activity Bar", "显示活动栏"), title("Show dock panel buttons at the side of the window.", "在窗口侧边显示停靠面板按钮。")),
    choice(.activity, "activity_bar.position", 0, &sides, title("Activity Bar Position", "活动栏位置"), title("Which side of the window the activity bar is on.", "活动栏位于窗口的哪一侧。")),
    number(.activity, "activity_bar.icon_size", 0, 12, 48, 1, false, title("Icon Size", "图标大小"), title("Activity bar icon size in pixels; Auto follows the UI font size.", "活动栏图标大小（像素）；自动模式跟随界面字号。")),

    toggle(.status, "project_panel.button", true, title("Project Panel Button", "项目面板按钮"), title("Show the project panel button in the status bar.", "在状态栏显示项目面板按钮。")),
    toggle(.status, "status_bar.active_language_button", true, title("Active Language Button", "当前语言按钮"), title("Show the active language in the status bar.", "在状态栏显示当前语言。")),
    choice(.status, "status_bar.active_encoding_button", 2, &.{ option("enabled", "Always", "始终"), option("disabled", "Never", "从不"), option("non_utf8", "Non-UTF-8", "非 UTF-8") }, title("Active Encoding Button", "当前编码按钮"), title("Control when to show the document encoding.", "设置何时显示文档编码。")),
    toggle(.status, "status_bar.cursor_position_button", true, title("Cursor Position Button", "光标位置按钮"), title("Show the cursor position in the status bar.", "在状态栏显示光标位置。")),
    toggle(.status, "status_bar.line_endings_button", false, title("Line Endings Button", "换行符按钮"), title("Show the current line endings in the status bar.", "在状态栏显示当前换行符。")),
    toggle(.status, "terminal.button", true, title("Terminal Button", "终端按钮"), title("Show the terminal button in the status bar.", "在状态栏显示终端按钮。")),
    toggle(.status, "diagnostics.button", true, title("Diagnostics Button", "诊断按钮"), title("Show the project diagnostics button in the status bar.", "在状态栏显示项目诊断按钮。")),
    toggle(.status, "debugger.button", true, title("Debugger Button", "调试器按钮"), title("Show the debugger button in the activity bar, or in the status bar when the activity bar is hidden.", "在活动栏显示调试器按钮；活动栏隐藏时改在状态栏显示。")),
    toggle(.status, "status_bar.show_active_file", false, title("Active File Name", "当前文件名"), title("Show the active file name in the status bar.", "在状态栏显示当前文件名。")),

    toggle(.title, "title_bar.show_branch_status_icon", false, title("Show Branch Status Icon", "显示分支状态图标"), title("Show Git status indicators on the branch icon.", "在分支图标上显示 Git 状态指示。")),
    toggle(.title, "title_bar.show_branch_name", true, title("Show Branch Name", "显示分支名称"), title("Show the branch name button in the title bar.", "在标题栏显示分支名称按钮。")),
    toggle(.title, "title_bar.show_worktree_name", true, title("Show Worktree Name", "显示工作树名称"), title("Show the worktree name button in the title bar.", "在标题栏显示工作树名称按钮。")),
    toggle(.title, "title_bar.show_project_items", true, title("Show Project Items", "显示项目信息"), title("Show the project host and name in the title bar.", "在标题栏显示项目主机和名称。")),
    toggle(.title, "title_bar.show_onboarding_banner", true, title("Show Onboarding Banner", "显示新功能横幅"), title("Show banners announcing new features.", "显示介绍新功能的横幅。")),
    toggle(.title, "title_bar.show_menus", false, title("Show Menus", "显示菜单"), title("Show menus in the title bar.", "在标题栏显示菜单。")),
    choice(.title, "title_bar.button_layout", 0, &.{ option("platform_default", "Platform Default", "平台默认"), option("standard", "Standard", "标准"), option("custom", "Custom", "自定义") }, title("Button Layout", "按钮布局"), title("Window control layout for client decorations. Native Windows controls follow the system.", "自绘窗口的控制按钮布局。Windows 原生按钮由系统控制。")),

    toggle(.tab_bar, "tab_bar.show", true, title("Show Tab Bar", "显示标签栏"), title("Show the tab bar in the editor.", "在编辑器中显示标签栏。")),
    toggle(.tab_bar, "tabs.git_status", false, title("Show Git Status in Tabs", "在标签页显示 Git 状态"), title("Show the Git status of each open file in its tab.", "在标签页显示当前文件的 Git 状态。")),
    toggle(.tab_bar, "tabs.file_icons", true, title("Show File Icons in Tabs", "在标签页显示文件图标"), title("Show file icons in editor tabs.", "在编辑器标签页显示文件图标。")),
    choice(.tab_bar, "tabs.close_position", 1, &sides, title("Tab Close Position", "标签页关闭按钮位置"), title("Position of the close button in a tab.", "设置标签页关闭按钮的位置。")),
    number(.tab_bar, "max_tabs", 0, 0, 16777216, 1, true, title("Maximum Tabs", "最大标签页数量"), title("Limit open tabs per pane (0 means unlimited). Unsaved tabs are not closed.", "限制每个窗格打开的标签页数量（0 表示不限）。未保存的标签页不会被关闭。")),
    toggle(.tab_bar, "tab_bar.show_nav_history_buttons", true, title("Show Navigation History Buttons", "显示导航历史按钮"), title("Show back and forward buttons in the tab bar.", "在标签栏显示后退和前进按钮。")),
    toggle(.tab_bar, "tab_bar.show_tab_bar_buttons", true, title("Show Tab Bar Buttons", "显示标签栏按钮"), title("Show New, Split Pane, and Zoom controls in the tab bar.", "在标签栏显示新建、拆分窗格和缩放按钮。")),
    toggle(.tab_bar, "tab_bar.show_pinned_tabs_in_separate_row", false, title("Pinned Tabs Layout", "固定标签页布局"), title("Show pinned tabs in their own row above other tabs.", "在其他标签页上方单独显示一行固定标签页。")),

    choice(.tabs, "tabs.activate_on_close", 0, &.{ option("history", "Previously Active", "上次活动标签页"), option("neighbour", "Right Neighbour", "右侧相邻标签页"), option("left_neighbour", "Left Neighbour", "左侧相邻标签页") }, title("Activate on Close", "关闭后激活"), title("Choose which tab to activate after closing the current tab.", "选择关闭当前标签页后要激活的标签页。")),
    choice(.tabs, "tabs.show_diagnostics", 0, &.{ option("off", "Off", "关闭"), option("errors", "Errors", "仅错误"), option("all", "Errors and Warnings", "错误和警告") }, title("Tab Show Diagnostics", "在标签页显示诊断"), title("Mark files with diagnostics when file icons are visible.", "显示文件图标时，在标签页标记文件诊断。")),
    choice(.tabs, "tabs.show_close_button", 1, &.{ option("always", "Always", "始终"), option("hover", "On Hover", "悬停时"), option("hidden", "Hidden", "隐藏") }, title("Show Close Button", "显示关闭按钮"), title("Choose when the tab close button is visible.", "选择何时显示标签页关闭按钮。")),

    toggle(.preview, "preview_tabs.enabled", true, title("Preview Tabs Enabled", "启用预览标签页"), title("Open previews in a reusable tab.", "在可复用的标签页中打开预览。")),
    toggle(.preview, "preview_tabs.enable_preview_from_project_panel", true, title("Enable Preview From Project Panel", "从项目面板打开预览"), title("Open a preview when selecting a file in the project panel.", "从项目面板选择文件时以预览方式打开。")),
    toggle(.preview, "preview_tabs.enable_preview_from_file_finder", false, title("Enable Preview From File Finder", "从文件查找器打开预览"), title("Open a preview when choosing a file from the file finder.", "从文件查找器选择文件时以预览方式打开。")),
    toggle(.preview, "preview_tabs.enable_preview_from_multibuffer", true, title("Enable Preview From Multibuffer", "从多缓冲区打开预览"), title("Open files from a multibuffer as previews.", "从多缓冲区以预览方式打开文件。")),
    toggle(.preview, "preview_tabs.enable_preview_multibuffer_from_code_navigation", false, title("Enable Preview Multibuffer From Code Navigation", "代码导航时预览多缓冲区"), title("Open code navigation results in a preview when they form a multibuffer.", "代码导航结果为多缓冲区时，以预览方式打开。")),
    toggle(.preview, "preview_tabs.enable_preview_file_from_code_navigation", true, title("Enable Preview File From Code Navigation", "代码导航时预览文件"), title("Open single-file code navigation results in a preview.", "代码导航结果为单个文件时，以预览方式打开。")),
    toggle(.preview, "preview_tabs.enable_keep_preview_on_code_navigation", false, title("Enable Keep Preview on Code Navigation", "代码导航时保留预览状态"), title("Keep the source tab in preview mode when navigating away; the next preview may replace it.", "导航离开时保持源标签页的预览状态；下一个预览可能替换它。")),

    choice(.layout, "bottom_dock_layout", 0, &.{ option("contained", "Contained", "位于两侧之间"), option("full", "Full Width", "全宽"), option("left_aligned", "Left Aligned", "左对齐"), option("right_aligned", "Right Aligned", "右对齐") }, title("Bottom Dock Layout", "底部停靠布局"), title("Choose how the bottom dock spans the workspace.", "选择底部停靠区域在工作区中的横向布局。")),
    number(.layout, "centered_layout.left_padding", 0.2, 0, 0.4, 0.01, false, title("Centered Layout Left Padding", "居中布局左侧留白"), title("Left padding as a fraction of workspace width.", "设置左侧留白占工作区宽度的比例。")),
    number(.layout, "centered_layout.right_padding", 0.2, 0, 0.4, 0.01, false, title("Centered Layout Right Padding", "居中布局右侧留白"), title("Right padding as a fraction of workspace width.", "设置右侧留白占工作区宽度的比例。")),
    toggle(.layout, "focus_follows_mouse.enabled", false, title("Focus Follows Mouse", "焦点跟随鼠标"), title("Focus a pane when the pointer hovers over it.", "鼠标悬停时聚焦相应窗格。")),
    number(.layout, "focus_follows_mouse.debounce_ms", 250, 0, 16777216, 50, true, title("Focus Follows Mouse Debounce (ms)", "焦点跟随鼠标延迟（毫秒）"), title("Wait this long before moving focus to the hovered pane.", "鼠标悬停达到指定时间后才转移焦点。")),

    text(.window, "window_title_format", "${projectName}${separator}${fileName}", title("Title Format", "标题格式"), title("Window title template. Variables: ${projectName}, ${fileName}, ${filePath}, ${relativePath}, ${fileStem}, ${remoteName}, ${remoteHost}, ${appName}, ${branch}, ${separator}.", "窗口标题模板。可用变量：${projectName}、${fileName}、${filePath}、${relativePath}、${fileStem}、${remoteName}、${remoteHost}、${appName}、${branch}、${separator}。")),
    text(.window, "window_title_separator", " — ", title("Title Separator", "标题分隔符"), title("Text substituted for ${separator}; surrounding whitespace is preserved.", "替换 ${separator} 的文本；保留首尾空格。")),
    toggle(.window, "use_system_window_tabs", false, title("Use System Window Tabs", "使用系统窗口标签页"), title("macOS only. Allow windows to group using the system tabbing preference.", "仅限 macOS。根据系统标签页设置将窗口分组。")),
    choice(.window, "fullscreen_mode", 0, &.{ option("native", "Native", "原生"), option("simple", "Simple", "简易") }, title("Fullscreen Mode", "全屏模式"), title("macOS only. Choose native fullscreen or cover the entire screen, including the menu bar.", "仅限 macOS。选择原生全屏，或覆盖整个屏幕（包括菜单栏）。")),
    choice(.window, "window_decorations", @backingInt(WindowDecorations.client), &.{ option("client", "Client", "客户端"), option("server", "System", "系统") }, title("Window Decorations", "窗口装饰"), title("Use Autocode’s title bar or the native Windows frame. Restart Autocode to apply.", "使用 Autocode 自绘标题栏或 Windows 原生边框。重启 Autocode 后生效。")),

    number(.modifiers, "active_pane_modifiers.inactive_opacity", 1, 0, 1, 0.05, false, title("Inactive Opacity", "非活动窗格不透明度"), title("Opacity of inactive panes, from 0 (invisible) to 1 (opaque).", "非活动窗格的不透明度，0 为不可见，1 为完全不透明。")),
    number(.modifiers, "active_pane_modifiers.border_size", 0, 0, 100, 1, false, title("Border Size", "边框大小"), title("Inset border thickness around the active pane; 0 disables it.", "活动窗格的内嵌边框宽度；0 表示不显示。")),
    toggle(.modifiers, "zoomed_padding", true, title("Zoomed Padding", "放大窗格留白"), title("Show padding around a zoomed pane.", "在放大的窗格周围保留空白。")),
    toggle(.modifiers, "close_panel_on_toggle", false, title("Close Panel on Toggle", "切换时关闭面板"), title("Close the focused panel when toggling focus back to the editor.", "将焦点切回编辑器时关闭原先聚焦的面板。")),

    choice(.split, "pane_split_direction_vertical", 1, &sides, title("Vertical Split Direction", "垂直拆分方向"), title("Place the new pane to the left or right.", "将新窗格放在左侧或右侧。")),
    choice(.split, "pane_split_direction_horizontal", 1, &.{ option("up", "Up", "上"), option("down", "Down", "下") }, title("Horizontal Split Direction", "水平拆分方向"), title("Place the new pane above or below.", "将新窗格放在上方或下方。")),
};

// Keep IDs independent of Field: its conditional metadata refers back to E.Id.
pub const ids = [_][:0]const u8{
    "activity_bar_show",                                   "activity_bar_position",                                        "activity_bar_icon_size",
    "project_panel_button",                                "status_bar_active_language_button",                            "status_bar_active_encoding_button",
    "status_bar_cursor_position_button",                   "status_bar_line_endings_button",                               "terminal_button",
    "diagnostics_button",                                  "debugger_button",                                              "status_bar_show_active_file",
    "title_bar_show_branch_status_icon",                   "title_bar_show_branch_name",                                   "title_bar_show_worktree_name",
    "title_bar_show_project_items",                        "title_bar_show_onboarding_banner",                             "title_bar_show_menus",
    "title_bar_button_layout",                             "tab_bar_show",                                                 "tabs_git_status",
    "tabs_file_icons",                                     "tabs_close_position",                                          "max_tabs",
    "tab_bar_show_nav_history_buttons",                    "tab_bar_show_tab_bar_buttons",                                 "tab_bar_show_pinned_tabs_in_separate_row",
    "tabs_activate_on_close",                              "tabs_show_diagnostics",                                        "tabs_show_close_button",
    "preview_tabs_enabled",                                "preview_tabs_enable_preview_from_project_panel",               "preview_tabs_enable_preview_from_file_finder",
    "preview_tabs_enable_preview_from_multibuffer",        "preview_tabs_enable_preview_multibuffer_from_code_navigation", "preview_tabs_enable_preview_file_from_code_navigation",
    "preview_tabs_enable_keep_preview_on_code_navigation", "bottom_dock_layout",                                           "centered_layout_left_padding",
    "centered_layout_right_padding",                       "focus_follows_mouse_enabled",                                  "focus_follows_mouse_debounce_ms",
    "window_title_format",                                 "window_title_separator",                                       "use_system_window_tabs",
    "fullscreen_mode",                                     "window_decorations",                                           "active_pane_modifiers_inactive_opacity",
    "active_pane_modifiers_border_size",                   "zoomed_padding",                                               "close_panel_on_toggle",
    "pane_split_direction_vertical",                       "pane_split_direction_horizontal",
};

comptime {
    @setEvalBranchQuota(4000);
    for (ids, fields) |id, setting| {
        if (id.len != setting.path.len) @compileError("window layout ID does not match its path");
        for (id, setting.path) |a, b| {
            if (a != (if (b == '.') '_' else b)) @compileError("window layout ID does not match its path");
        }
    }
}

pub fn groupIndex(f: *const Field) ?usize {
    return if (f.group >= base and f.group < base + groups.len) f.group - base else null;
}

const sides = [_]E.Choice{ option("left", "Left", "左"), option("right", "Right", "右") };

fn title(en: []const u8, zh: []const u8) E.Title {
    return .{ .en = en, .zh = zh };
}

fn option(json: []const u8, en: []const u8, zh: []const u8) E.Choice {
    return .{ .json = json, .title = title(en, zh) };
}

fn field(group: Group, path: []const u8, kind: E.Kind, default: E.Value, name: E.Title, detail: E.Title) Field {
    return .{ .group = base + @backingInt(group), .path = path, .scope = .global, .kind = kind, .default = default, .title = name, .detail = detail };
}

fn toggle(group: Group, path: []const u8, default: bool, name: E.Title, detail: E.Title) Field {
    return field(group, path, .toggle, .{ .flag = default }, name, detail);
}

fn choice(group: Group, path: []const u8, default: u8, choices: []const E.Choice, name: E.Title, detail: E.Title) Field {
    return field(group, path, .{ .choice = choices }, .{ .choice = default }, name, detail);
}

fn number(group: Group, path: []const u8, default: f32, min: f32, max: f32, step: f32, integer: bool, name: E.Title, detail: E.Title) Field {
    return field(group, path, .{ .number = .{ .min = min, .max = max, .step = step, .integer = integer } }, .{ .number = default }, name, detail);
}

fn text(group: Group, path: []const u8, default: []const u8, name: E.Title, detail: E.Title) Field {
    return field(group, path, .text, .{ .text = default }, name, detail);
}
