//! Panels settings, in reference page order.
const E = @import("editor_settings.zig");
const base = E.groups.len + E.language_tools.groups.len + E.search_files.groups.len + E.window_layout.groups.len;

pub const Group = enum { project, search, terminal, outline, git, debugger };
pub const groups = [_]E.Title{
    title("Project Panel", "项目面板"),
    title("Search Panel", "搜索面板"),
    title("Terminal Panel", "终端面板"),
    title("Outline Panel", "大纲面板"),
    title("Git Panel", "Git 面板"),
    title("Debugger Panel", "调试器面板"),
};

pub const default_tooltip_delay_ms = 1500;
pub const DockSide = enum { left, right };
pub const DockPosition = enum { left, right, bottom };
pub const TitleTooltipDelay = enum { default, custom, disabled };
pub const EntrySpacing = enum { comfortable, standard };
pub const FolderIndicator = enum { icon, chevron, both };
const ShowScrollbar = E.ShowScrollbar;
pub const ShowDiagnostics = enum { off, errors, all };
pub const ShowIndentGuides = enum { always, never };
pub const ProjectSortMode = enum { directories_first, mixed, files_first };
pub const ProjectSortOrder = enum { default, upper, lower, unicode };
pub const ProjectOpenMode = enum { single_click, double_click };
pub const GitStatusStyle = enum { icon, label_color };
pub const GitSortBy = enum { path, name };
pub const GitGroupBy = enum { none, status, staging };
pub const GitClickBehavior = enum { project_diff, file_diff, view_file };

pub const fields = [_]E.Field{
    choice(.project, "project_panel.dock", @backingInt(DockSide.left), &optionsDockSide, title("Project Panel Dock", "项目面板停靠位置"), title("Where to dock the project panel.", "项目面板停靠的位置。")),
    number(.project, "project_panel.default_width", 240, 0, 8192, 10, false, title("Project Panel Default Width", "项目面板默认宽度"), title("Default width of the project panel in pixels.", "项目面板的默认宽度（像素）。")),
    choice(.project, "project_panel.title_tooltip_delay", @backingInt(TitleTooltipDelay.default), &optionsTitleTooltipDelay, title("Project Panel Title Tooltips Delay", "项目面板标题提示延迟"), title("Delay in milliseconds before tooltips appear for project panel titles.", "项目面板标题提示出现前的延迟（毫秒）。")),
    withCustomDelay(number(.project, "project_panel.title_tooltip_delay.custom", default_tooltip_delay_ms, 0, 16777216, 50, true, title("Custom Delay", "自定义延迟"), title("Delay in milliseconds of the project panel title tooltips.", "项目面板标题提示的延迟（毫秒）。"))),
    toggle(.project, "project_panel.hide_gitignore", false, title("Hide .gitignore", "隐藏 .gitignore 中的项"), title("Whether to hide the gitignore entries in the project panel.", "是否在项目面板中隐藏 gitignore 中的项。")),
    choice(.project, "project_panel.entry_spacing", @backingInt(EntrySpacing.standard), &optionsEntrySpacing, title("Entry Spacing", "条目间距"), title("Spacing between worktree entries in the project panel.", "项目面板中工作树条目之间的间距。")),
    toggle(.project, "project_panel.file_icons", true, title("File Icons", "文件图标"), title("Show file icons in the project panel.", "在项目面板中显示文件图标。")),
    choice(.project, "project_panel.folder_indicator", @backingInt(FolderIndicator.icon), &optionsFolderIndicator, title("Folder Indicator", "文件夹标识"), title("What to show for directories in the project panel.", "在项目面板中为文件夹显示的内容。")),
    toggle(.project, "project_panel.git_status", true, title("Git Status", "Git 状态"), title("Show Git status for the active file in the project panel.", "在项目面板中显示当前文件的 Git 状态。")),
    number(.project, "project_panel.indent_size", 20, 0, 128, 1, false, title("Indent Size", "缩进大小"), title("Amount of indentation for nested items.", "嵌套项的缩进量。")),
    toggle(.project, "project_panel.auto_reveal_entries", true, title("Auto Reveal Entries", "自动显示条目"), title("Whether to reveal entries in the project panel automatically when a corresponding project entry becomes active.", "对应的项目条目变为活动状态时，是否自动在项目面板中显示该条目。")),
    toggle(.project, "project_panel.starts_open", true, title("Starts Open", "启动时打开"), title("Whether the project panel should open on startup.", "启动时是否打开项目面板。")),
    toggle(.project, "project_panel.auto_fold_dirs", true, title("Auto Fold Directories", "自动合并文件夹"), title("Whether to fold directories automatically and show compact folders when a directory has only one subdirectory inside.", "当文件夹内只有一个子文件夹时，是否自动将它们合并为一行显示。")),
    toggle(.project, "project_panel.bold_folder_labels", false, title("Bold Folder Labels", "文件夹名称加粗"), title("Whether to show folder names with bold text in the project panel.", "是否在项目面板中以粗体显示文件夹名称。")),
    choice(.project, "project_panel.scrollbar.show", null, &optionsShowScrollbar, title("Show Scrollbar", "显示滚动条"), title("Show the scrollbar in the project panel.", "在项目面板中显示滚动条。")),
    toggle(.project, "project_panel.scrollbar.horizontal_scroll", true, title("Horizontal Scroll", "水平滚动"), title("Whether to allow horizontal scrolling in the project panel. When disabled, the view is always locked to the leftmost position and long file names are clipped.", "是否允许在项目面板中水平滚动。停用时，视图始终固定在最左侧，过长的文件名会被截断。")),
    choice(.project, "project_panel.show_diagnostics", @backingInt(ShowDiagnostics.all), &optionsShowDiagnostics, title("Show Diagnostics", "显示诊断"), title("Choose which diagnostics to mark for the active file in the project panel.", "选择在项目面板中为当前文件标记的诊断类型。")),
    toggle(.project, "project_panel.diagnostic_badges", false, title("Diagnostic Badges", "诊断徽标"), title("Show error and warning counts next to the active file name.", "在当前文件名旁显示错误和警告数量徽标。")),
    toggle(.project, "project_panel.git_status_indicator", false, title("Git Status Indicator", "Git 状态标记"), title("Show a Git status indicator next to the active file name.", "在当前文件名旁显示 Git 状态标记。")),
    toggle(.project, "project_panel.sticky_scroll", true, title("Sticky Scroll", "粘性滚动"), title("Whether to stick parent directories at top of the project panel.", "是否将父文件夹固定在项目面板顶部。")),
    choice(.project, "project_panel.indent_guides.show", @backingInt(ShowIndentGuides.always), &optionsShowIndentGuides, title("Show Indent Guides", "显示缩进参考线"), title("Show indent guides in the project panel.", "在项目面板中显示缩进参考线。")),
    toggle(.project, "project_panel.drag_and_drop", true, title("Drag and Drop", "拖放"), title("Whether to enable drag-and-drop operations in the project panel.", "是否在项目面板中启用拖放操作。")),
    toggle(.project, "project_panel.hide_root", false, title("Hide Root", "隐藏根目录"), title("Whether to hide the root entry when only one folder is open in the window.", "窗口中只打开一个文件夹时，是否隐藏根条目。")),
    toggle(.project, "project_panel.hide_hidden", false, title("Hide Hidden", "隐藏隐藏文件"), title("Whether to hide the hidden entries in the project panel.", "是否在项目面板中隐藏隐藏文件。")),
    choice(.project, "project_panel.sort_mode", @backingInt(ProjectSortMode.directories_first), &optionsProjectSortMode, title("Sort Mode", "排序模式"), title("Sort order for entries in the project panel.", "项目面板中条目的排序方式。")),
    choice(.project, "project_panel.sort_order", @backingInt(ProjectSortOrder.default), &optionsProjectSortOrder, title("Sort Order", "排序顺序"), title("Whether to sort file and folder names case-sensitively in the project panel.", "在项目面板中是否区分大小写排序文件和文件夹名称。")),
    choice(.project, "project_panel.open_mode", @backingInt(ProjectOpenMode.single_click), &optionsProjectOpenMode, title("Open Mode", "打开方式"), title("Whether files open with a single click or a double click.", "单击还是双击打开文件。")),
    toggle(.project, "project_panel.auto_open.on_create", true, title("Auto Open Files On Create", "创建后自动打开文件"), title("Whether to automatically open newly created files in the editor.", "是否在编辑器中自动打开新创建的文件。")),
    toggle(.project, "project_panel.auto_open.on_paste", true, title("Auto Open Files On Paste", "粘贴后自动打开文件"), title("Whether to automatically open files after pasting or duplicating them.", "粘贴或复制文件后是否自动打开它们。")),
    toggle(.project, "project_panel.auto_open.on_drop", true, title("Auto Open Files On Drop", "拖入后自动打开文件"), title("Whether to open files after a successful drop into the project panel.", "文件成功拖入项目面板后，是否自动打开。")),
    field(.project, "hidden_files", .json, .{ .names = &.{ "**/.*" } }, title("Hidden Files", "隐藏文件"), title("Globs to match files that will be considered \"hidden\" and can be hidden from the project panel.", "用于匹配“隐藏”文件的 Glob 模式，这些文件可以在项目面板中隐藏。")),

    toggle(.search, "search_panel.button", true, title("Search Panel Button", "搜索面板按钮"), title("Show the search panel button in the activity bar.", "在活动栏中显示搜索面板按钮。")),
    choice(.search, "search_panel.dock", @backingInt(DockSide.left), &optionsDockSide, title("Search Panel Dock", "搜索面板停靠位置"), title("Where to dock the search panel.", "搜索面板停靠的位置。")),
    number(.search, "search_panel.default_width", 300, 0, 8192, 10, false, title("Search Panel Default Width", "搜索面板默认宽度"), title("Default width of the search panel in pixels.", "搜索面板的默认宽度（像素）。")),

    toggle(.terminal, "terminal.starts_open", false, title("Starts Open", "启动时打开"), title("Whether the terminal panel should open on startup.", "启动时是否打开终端面板。")),
    toggle(.terminal, "terminal.flexible", true, title("Terminal Panel Flexible Sizing", "终端面板弹性尺寸"), title("Whether the terminal panel should use flexible (proportional) sizing when docked to the left or right.", "终端面板停靠在左侧或右侧时，是否使用弹性（按比例）尺寸。")),
    toggle(.terminal, "terminal.show_count_badge", false, title("Show Count Badge", "显示数量徽标"), title("Show a badge on the terminal panel icon with the count of open terminals.", "在终端面板图标上显示已打开终端数量的徽标。")),

    toggle(.outline, "outline_panel.button", true, title("Outline Panel Button", "大纲面板按钮"), title("Show the outline panel button in the status bar.", "在状态栏中显示大纲面板按钮。")),
    choice(.outline, "outline_panel.dock", @backingInt(DockSide.left), &optionsDockSide, title("Outline Panel Dock", "大纲面板停靠位置"), title("Where to dock the outline panel.", "大纲面板停靠的位置。")),
    number(.outline, "outline_panel.default_width", 300, 0, 8192, 10, false, title("Outline Panel Default Width", "大纲面板默认宽度"), title("Default width of the outline panel in pixels.", "大纲面板的默认宽度（像素）。")),
    toggle(.outline, "outline_panel.file_icons", true, title("File Icons", "文件图标"), title("Show file icons in the outline panel.", "在大纲面板中显示文件图标。")),
    choice(.outline, "outline_panel.folder_indicator", @backingInt(FolderIndicator.icon), &optionsFolderIndicator, title("Folder Indicator", "文件夹标识"), title("What to show for directories in the outline panel.", "在大纲面板中为文件夹显示的内容。")),
    toggle(.outline, "outline_panel.git_status", true, title("Git Status", "Git 状态"), title("Show the Git status in the outline panel.", "在大纲面板中显示 Git 状态。")),
    number(.outline, "outline_panel.indent_size", 20, 0, 128, 1, false, title("Indent Size", "缩进大小"), title("Amount of indentation for nested items.", "嵌套项的缩进量。")),
    toggle(.outline, "outline_panel.auto_reveal_entries", true, title("Auto Reveal Entries", "自动显示条目"), title("Whether to reveal when a corresponding outline entry becomes active.", "对应的大纲条目变为活动状态时，是否自动显示该条目。")),
    toggle(.outline, "outline_panel.auto_fold_dirs", true, title("Auto Fold Directories", "自动合并文件夹"), title("Whether to fold directories automatically when a directory contains only one subdirectory.", "当文件夹内只有一个子文件夹时，是否自动将它们合并为一行显示。")),
    choice(.outline, "outline_panel.indent_guides.show", @backingInt(ShowIndentGuides.always), &optionsShowIndentGuides, title("Show Indent Guides", "显示缩进参考线"), title("When to show indent guides in the outline panel.", "何时在大纲面板中显示缩进参考线。")),
    toggle(.outline, "outline_panel.multi_buffer_hide_symbols", false, title("Hide Symbols in Multi-Buffers", "在多缓冲区中隐藏符号"), title("Whether to hide symbols, excerpts and search matches in the outline panel when a multi-buffer view is active.", "多缓冲区视图处于活动状态时，是否在大纲面板中隐藏符号、摘录和搜索匹配项。")),

    toggle(.git, "git_panel.button", true, title("Git Panel Button", "Git 面板按钮"), title("Show the Git panel button in the status bar.", "在状态栏中显示 Git 面板按钮。")),
    choice(.git, "git_panel.dock", @backingInt(DockPosition.left), &optionsDockPosition, title("Git Panel Dock", "Git 面板停靠位置"), title("Where to dock the Git panel.", "Git 面板停靠的位置。")),
    toggle(.git, "git_panel.starts_open", false, title("Starts Open", "启动时打开"), title("Whether the git panel should open on startup.", "启动时是否打开 Git 面板。")),
    number(.git, "git_panel.default_width", 360, 0, 8192, 10, false, title("Git Panel Default Width", "Git 面板默认宽度"), title("Default width of the Git panel in pixels.", "Git 面板的默认宽度（像素）。")),
    choice(.git, "git_panel.status_style", @backingInt(GitStatusStyle.icon), &optionsGitStatusStyle, title("Git Panel Status Style", "Git 面板状态样式"), title("How entry statuses are displayed.", "条目状态的显示方式。")),
    field(.git, "git_panel.fallback_branch_name", .text, .{ .text = "main" }, title("Fallback Branch Name", "后备分支名称"), title("Initial branch for repositories initialized by Autocode. External Git configuration is not read.", "Autocode 初始化仓库时使用的分支名。不读取外部 Git 配置。")),
    choice(.git, "git_panel.sort_by", @backingInt(GitSortBy.path), &optionsGitSortBy, title("Sort By", "排序依据"), title("How to sort entries in the git panel.", "Git 面板中条目的排序方式。")),
    choice(.git, "git_panel.group_by", @backingInt(GitGroupBy.status), &optionsGitGroupBy, title("Group By", "分组依据"), title("How to group entries in the git panel.", "Git 面板中条目的分组方式。")),
    toggle(.git, "git_panel.collapse_untracked_diff", false, title("Collapse Untracked Diff", "折叠未跟踪的差异"), title("Whether to collapse untracked files in the diff panel.", "是否在差异面板中折叠未跟踪的文件。")),
    toggle(.git, "git_panel.tree_view", false, title("Tree View", "树状视图"), title("Enable to show entries in tree view list, disable to show in flat view list.", "启用后以树状列表显示条目，停用后以平铺列表显示。")),
    toggle(.git, "git_panel.file_icons", false, title("File Icons", "文件图标"), title("Show file icons next to the Git status icon.", "在 Git 状态图标旁显示文件图标。")),
    choice(.git, "git_panel.folder_indicator", @backingInt(FolderIndicator.icon), &optionsFolderIndicator, title("Folder Indicator", "文件夹标识"), title("What to show for directories in the git panel.", "在 Git 面板中为文件夹显示的内容。")),
    toggle(.git, "git_panel.diff_stats", true, title("Diff Stats", "差异统计"), title("Whether to show the addition/deletion change count next to each file in the Git panel.", "是否在 Git 面板中每个文件旁显示新增和删除的行数。")),
    choice(.git, "git_panel.entry_primary_click_action", @backingInt(GitClickBehavior.project_diff), &optionsGitClickBehavior, title("Primary Click Behavior", "单击行为"), title("Default action when clicking a changed file in the Git panel.", "在 Git 面板中单击已更改文件时的默认操作。")),
    toggle(.git, "git_panel.show_count_badge", true, title("Show Count Badge", "显示数量徽标"), title("Whether to show a badge on the git panel icon with the count of uncommitted changes.", "是否在 Git 面板图标上显示未提交更改数量的徽标。")),
    number(.git, "git_panel.commit_title_max_length", 0, 0, 16777216, 1, true, title("Commit Title Max Length", "提交标题最大长度"), title("Maximum length of the commit message title before a warning is shown. Set to 0 to disable.", "提交信息标题超过此长度时显示警告。设为 0 可停用。")),
    choice(.git, "git_panel.scrollbar.show", null, &optionsShowScrollbar, title("Scroll Bar", "滚动条"), title("How and when the scrollbar should be displayed.", "滚动条的显示方式和时机。")),

    choice(.debugger, "debugger.dock", @backingInt(DockPosition.left), &optionsDockPosition, title("Debugger Panel Dock", "调试器面板停靠位置"), title("The dock position of the debug panel.", "调试面板的停靠位置。")),
};

// Keep IDs independent of Field: conditional metadata refers back to E.Id.
pub const ids = [_][:0]const u8{
    "project_panel_dock",
    "project_panel_default_width",
    "project_panel_title_tooltip_delay",
    "project_panel_title_tooltip_delay_ms",
    "project_panel_hide_gitignore",
    "project_panel_entry_spacing",
    "project_panel_file_icons",
    "project_panel_folder_indicator",
    "project_panel_git_status",
    "project_panel_indent_size",
    "project_panel_auto_reveal_entries",
    "project_panel_starts_open",
    "project_panel_auto_fold_dirs",
    "project_panel_bold_folder_labels",
    "project_panel_scrollbar_show",
    "project_panel_scrollbar_horizontal_scroll",
    "project_panel_show_diagnostics",
    "project_panel_diagnostic_badges",
    "project_panel_git_status_indicator",
    "project_panel_sticky_scroll",
    "project_panel_indent_guides_show",
    "project_panel_drag_and_drop",
    "project_panel_hide_root",
    "project_panel_hide_hidden",
    "project_panel_sort_mode",
    "project_panel_sort_order",
    "project_panel_open_mode",
    "project_panel_auto_open_on_create",
    "project_panel_auto_open_on_paste",
    "project_panel_auto_open_on_drop",
    "hidden_files",
    "search_panel_button",
    "search_panel_dock",
    "search_panel_default_width",
    "terminal_starts_open",
    "terminal_flexible",
    "terminal_show_count_badge",
    "outline_panel_button",
    "outline_panel_dock",
    "outline_panel_default_width",
    "outline_panel_file_icons",
    "outline_panel_folder_indicator",
    "outline_panel_git_status",
    "outline_panel_indent_size",
    "outline_panel_auto_reveal_entries",
    "outline_panel_auto_fold_dirs",
    "outline_panel_indent_guides_show",
    "outline_panel_multi_buffer_hide_symbols",
    "git_panel_button",
    "git_panel_dock",
    "git_panel_starts_open",
    "git_panel_default_width",
    "git_panel_status_style",
    "git_panel_fallback_branch_name",
    "git_panel_sort_by",
    "git_panel_group_by",
    "git_panel_collapse_untracked_diff",
    "git_panel_tree_view",
    "git_panel_file_icons",
    "git_panel_folder_indicator",
    "git_panel_diff_stats",
    "git_panel_entry_primary_click_action",
    "git_panel_show_count_badge",
    "git_panel_commit_title_max_length",
    "git_panel_scrollbar_show",
    "debugger_dock",
};

pub const available = [_]E.Id{
    .project_panel_dock,
    .project_panel_default_width,
    .project_panel_title_tooltip_delay,
    .project_panel_title_tooltip_delay_ms,
    .project_panel_hide_gitignore,
    .project_panel_entry_spacing,
    .project_panel_file_icons,
    .project_panel_folder_indicator,
    .project_panel_git_status,
    .project_panel_indent_size,
    .project_panel_auto_reveal_entries,
    .project_panel_starts_open,
    .project_panel_auto_fold_dirs,
    .project_panel_bold_folder_labels,
    .project_panel_scrollbar_show,
    .project_panel_scrollbar_horizontal_scroll,
    .project_panel_show_diagnostics,
    .project_panel_diagnostic_badges,
    .project_panel_git_status_indicator,
    .project_panel_sticky_scroll,
    .project_panel_indent_guides_show,
    .project_panel_drag_and_drop,
    .project_panel_hide_root,
    .project_panel_hide_hidden,
    .project_panel_sort_mode,
    .project_panel_sort_order,
    .project_panel_open_mode,
    .project_panel_auto_open_on_create,
    .project_panel_auto_open_on_paste,
    .project_panel_auto_open_on_drop,
    .hidden_files,
    .search_panel_button,
    .search_panel_dock,
    .search_panel_default_width,
    .terminal_starts_open,
    .terminal_flexible,
    .terminal_show_count_badge,
    .outline_panel_button,
    .outline_panel_dock,
    .outline_panel_default_width,
    .outline_panel_file_icons,
    .outline_panel_folder_indicator,
    .outline_panel_git_status,
    .outline_panel_auto_fold_dirs,
    .outline_panel_multi_buffer_hide_symbols,
    .outline_panel_indent_size,
    .outline_panel_indent_guides_show,
    .outline_panel_auto_reveal_entries,
    .expand_outlines_with_depth,
    .git_panel_button,
    .git_panel_dock,
    .git_panel_starts_open,
    .git_panel_default_width,
    .git_panel_status_style,
    .git_panel_fallback_branch_name,
    .git_panel_sort_by,
    .git_panel_group_by,
    .git_panel_collapse_untracked_diff,
    .git_panel_tree_view,
    .git_panel_file_icons,
    .git_panel_folder_indicator,
    .git_panel_diff_stats,
    .git_panel_entry_primary_click_action,
    .git_panel_show_count_badge,
    .git_panel_commit_title_max_length,
    .git_panel_scrollbar_show,
    .debugger_dock,
};

pub fn groupIndex(f: *const E.Field) ?usize {
    return if (f.group >= base and f.group < base + groups.len) f.group - base else null;
}

const optionsDockSide = [_]E.Choice{
    option(DockSide.left, "Left", "左侧"),
    option(DockSide.right, "Right", "右侧"),
};
const optionsDockPosition = [_]E.Choice{
    option(DockPosition.left, "Left", "左侧"),
    option(DockPosition.right, "Right", "右侧"),
    option(DockPosition.bottom, "Bottom", "底部"),
};
const optionsTitleTooltipDelay = [_]E.Choice{
    option(TitleTooltipDelay.default, "Default", "默认"),
    option(TitleTooltipDelay.custom, "Custom", "自定义"),
    option(TitleTooltipDelay.disabled, "Disabled", "禁用"),
};
const optionsEntrySpacing = [_]E.Choice{
    option(EntrySpacing.comfortable, "Comfortable", "宽松"),
    option(EntrySpacing.standard, "Standard", "标准"),
};
const optionsFolderIndicator = [_]E.Choice{
    option(FolderIndicator.icon, "Icon", "图标"),
    option(FolderIndicator.chevron, "Chevron", "箭头"),
    option(FolderIndicator.both, "Both", "两者"),
};
const optionsShowScrollbar = [_]E.Choice{
    option(ShowScrollbar.auto, "Auto", "自动"),
    option(ShowScrollbar.system, "System", "跟随系统"),
    option(ShowScrollbar.always, "Always", "始终"),
    option(ShowScrollbar.never, "Never", "从不"),
};
const optionsShowDiagnostics = [_]E.Choice{
    option(ShowDiagnostics.off, "Off", "关闭"),
    option(ShowDiagnostics.errors, "Errors", "仅错误"),
    option(ShowDiagnostics.all, "Errors and Warnings", "错误和警告"),
};
const optionsShowIndentGuides = [_]E.Choice{
    option(ShowIndentGuides.always, "Always", "始终"),
    option(ShowIndentGuides.never, "Never", "从不"),
};
const optionsProjectSortMode = [_]E.Choice{
    option(ProjectSortMode.directories_first, "Directories First", "文件夹优先"),
    option(ProjectSortMode.mixed, "Mixed", "混合"),
    option(ProjectSortMode.files_first, "Files First", "文件优先"),
};
const optionsProjectSortOrder = [_]E.Choice{
    option(ProjectSortOrder.default, "Default", "默认"),
    option(ProjectSortOrder.upper, "Uppercase First", "大写优先"),
    option(ProjectSortOrder.lower, "Lowercase First", "小写优先"),
    option(ProjectSortOrder.unicode, "Unicode", "Unicode"),
};
const optionsProjectOpenMode = [_]E.Choice{
    option(ProjectOpenMode.single_click, "Single Click", "单击"),
    option(ProjectOpenMode.double_click, "Double Click", "双击"),
};
const optionsGitStatusStyle = [_]E.Choice{
    option(GitStatusStyle.icon, "Icon", "图标"),
    option(GitStatusStyle.label_color, "Label Color", "标签颜色"),
};
const optionsGitSortBy = [_]E.Choice{
    option(GitSortBy.path, "Path", "路径"),
    option(GitSortBy.name, "Name", "名称"),
};
const optionsGitGroupBy = [_]E.Choice{
    option(GitGroupBy.none, "None", "无"),
    option(GitGroupBy.status, "Status", "状态"),
    option(GitGroupBy.staging, "Staging", "暂存状态"),
};
const optionsGitClickBehavior = [_]E.Choice{
    option(GitClickBehavior.project_diff, "Project Diff", "项目差异"),
    option(GitClickBehavior.file_diff, "File Diff", "文件差异"),
    option(GitClickBehavior.view_file, "View File", "查看文件"),
};

fn title(en: []const u8, zh: []const u8) E.Title {
    return .{ .en = en, .zh = zh };
}

fn option(value: anytype, en: []const u8, zh: []const u8) E.Choice {
    return .{ .json = @tagName(value), .title = title(en, zh) };
}

fn field(group: Group, path: []const u8, kind: E.Kind, default: ?E.Value, name: E.Title, detail: E.Title) E.Field {
    return .{ .group = base + @backingInt(group), .path = path, .scope = .global, .kind = kind, .default = default, .title = name, .detail = detail };
}

fn toggle(group: Group, path: []const u8, default: bool, name: E.Title, detail: E.Title) E.Field {
    return field(group, path, .toggle, .{ .flag = default }, name, detail);
}

fn choice(group: Group, path: []const u8, default: ?u8, options: []const E.Choice, name: E.Title, detail: E.Title) E.Field {
    return field(group, path, .{ .choice = options }, if (default) |i| .{ .choice = i } else null, name, detail);
}

fn number(group: Group, path: []const u8, default: f32, min: f32, max: f32, step: f32, integer: bool, name: E.Title, detail: E.Title) E.Field {
    return field(group, path, .{ .number = .{ .min = min, .max = max, .step = step, .integer = integer } }, .{ .number = default }, name, detail);
}

fn withCustomDelay(setting: E.Field) E.Field {
    var f = setting;
    f.when = .{ .id = .project_panel_title_tooltip_delay, .choice = @backingInt(TitleTooltipDelay.custom) };
    return f;
}
