//! Version Control settings from the Rust reference page.
const E = @import("editor_settings.zig");
const base = E.groups.len + E.language_tools.groups.len + E.search_files.groups.len + E.window_layout.groups.len + E.panels.groups.len;

pub const GitGutter = enum { tracked_files, hide };
pub const InlineBlameLocation = enum { @"inline", status_bar };
pub const GraphDateFormat = enum { default, iso };
pub const HunkStyle = enum { staged_hollow, unstaged_hollow };
pub const DiffBase = enum { head, default_branch };
pub const PathStyle = enum { file_name_first, file_path_first };

pub const groups = [_]E.Title{
    title("Git Integration", "Git 集成"),
    title("Git Gutter", "Git 装订线"),
    title("Inline Git Blame", "行内 Git 逐行追溯"),
    title("Git Blame View", "Git 逐行追溯视图"),
    title("Git Graph", "Git 图谱"),
    title("Branch Picker", "分支选择器"),
    title("File Diff", "文件差异"),
    title("Git Hunks", "Git 差异块"),
};

pub const ids = [_][:0]const u8{
    "git_disable_git",                      "git_enable_status",         "git_enable_diff",                    "git_git_gutter",                 "git_gutter_debounce",
    "git_inline_blame_enabled",             "git_inline_blame_location", "git_inline_blame_delay_ms",          "git_inline_blame_padding",       "git_inline_blame_min_column",
    "git_inline_blame_show_commit_summary", "git_blame_show_avatar",     "git_branch_picker_show_author_name", "git_graph_date_format",          "git_file_diff_show_full_file",
    "git_hunk_style",                       "git_diff_base",             "git_path_style",                     "git_show_stage_restore_buttons", "git_remote_avatars",
};
pub const fields = [_]E.Field{
    toggle(.integration, "git.disable_git", false, title("Disable Git Integration", "停用 Git 集成"), title("Disable all Git integration features in autocode.", "停用 autocode 中所有的 Git 集成功能。")),
    toggle(.integration, "git.enable_status", true, title("Enable Git Status", "启用 Git 状态"), title("Show Git status information in the editor.", "在编辑器中显示 Git 状态信息。")),
    toggle(.integration, "git.enable_diff", true, title("Enable Git Diff", "启用 Git 差异"), title("Show Git diff information in the editor.", "在编辑器中显示 Git 差异信息。")),
    choice(.gutter, "git.git_gutter", &.{ option("tracked_files", "Tracked Files", "已跟踪文件"), option("hide", "Hide", "隐藏") }, .{ .choice = @backingInt(GitGutter.tracked_files) }, title("Visibility", "可见性"), title("Control whether Git status is shown in the editor's gutter.", "控制是否在编辑器装订线中显示 Git 状态。")),
    number(.gutter, "git.gutter_debounce", 0, 0, 60000, 100, title("Debounce", "防抖"), title("Debounce threshold in milliseconds after which changes are reflected in the Git gutter.", "Git 装订线反映更改前的防抖阈值（毫秒）。")),
    toggle(.inline_blame, "git.inline_blame.enabled", true, title("Enabled", "启用"), title("Whether or not to show Git blame data for the currently focused line.", "是否显示当前聚焦行的 Git 逐行追溯信息。")),
    choice(.inline_blame, "git.inline_blame.location", &.{ option("inline", "Inline", "行内"), option("status_bar", "Status Bar", "状态栏") }, .{ .choice = @backingInt(InlineBlameLocation.@"inline") }, title("Location", "位置"), title("Where to render Git blame when it is enabled.", "启用时在哪里显示 Git 逐行追溯信息。")),
    number(.inline_blame, "git.inline_blame.delay_ms", 0, 0, 60000, 100, title("Delay", "延迟"), title("The delay after which the inline blame information is shown.", "显示行内逐行追溯信息前的延迟。")),
    number(.inline_blame, "git.inline_blame.padding", 7, 0, 1000, 1, title("Padding", "内边距"), title("Padding between the end of the source line and the start of the inline blame in columns.", "源代码行末尾与行内逐行追溯信息之间的列内边距。")),
    number(.inline_blame, "git.inline_blame.min_column", 0, 0, 1000, 1, title("Minimum Column", "最小列"), title("The minimum column number at which to show the inline blame information.", "显示行内逐行追溯信息的最小列号。")),
    toggle(.inline_blame, "git.inline_blame.show_commit_summary", false, title("Show Commit Summary", "显示提交摘要"), title("Show commit summary as part of the inline blame.", "在行内逐行追溯信息中显示提交摘要。")),
    toggle(.blame, "git.blame.show_avatar", true, title("Show Avatar", "显示头像"), title("Show author avatars in Git Blame, using a local icon when a remote image is unavailable.", "在 Git 追溯视图中显示作者头像；没有远程头像时使用本地图标。")),
    toggle(.branch_picker, "git.branch_picker.show_author_name", true, title("Show Author Name", "显示作者名称"), title("Show author name as part of the commit information in branch picker.", "在分支选择器的提交信息中显示作者名称。")),
    choice(.graph, "git.graph_date_format", &.{ option("default", "Default", "默认"), option("iso", "ISO", "ISO") }, .{ .choice = @backingInt(GraphDateFormat.default) }, title("Date Format", "日期格式"), title("How commit dates are shown in the Git Graph.", "Git 图谱中提交日期的显示方式。")),
    toggle(.file_diff, "git.file_diff.show_full_file", true, title("Show Full File by Default", "默认显示完整文件"), title("Whether newly opened file diffs show the full file instead of changes only.", "新打开的文件差异是否显示完整文件而不只是更改。")),
    choice(.hunks, "git.hunk_style", &.{ option("staged_hollow", "Staged Hollow", "已暂存空心"), option("unstaged_hollow", "Unstaged Hollow", "未暂存空心") }, .{ .choice = @backingInt(HunkStyle.staged_hollow) }, title("Hunk Style", "差异块样式"), title("How Git hunks are displayed visually in the editor.", "Git 差异块在编辑器中的视觉显示方式。")),
    choice(.hunks, "git.diff_base", &.{ option("head", "HEAD", "HEAD"), option("default_branch", "Default Branch", "默认分支") }, .{ .choice = @backingInt(DiffBase.head) }, title("Diff Base", "差异基准"), title("Compare uncommitted changes against HEAD, or compare all changes on the current branch against its common ancestor with the default branch.", "以 HEAD 为基准查看未提交的更改，或以当前分支与默认分支的共同祖先为基准查看当前分支上的所有更改。")),
    choice(.hunks, "git.path_style", &.{ option("file_name_first", "File Name First", "文件名在前"), option("file_path_first", "File Path First", "文件路径在前") }, .{ .choice = @backingInt(PathStyle.file_name_first) }, title("Path Style", "路径样式"), title("Should the name or path be displayed first in the Git view.", "在 Git 视图中先显示名称还是路径。")),
    toggle(.hunks, "git.show_stage_restore_buttons", true, title("Show Stage/Restore Buttons", "显示暂存/还原按钮"), title("Whether to show the stage and restore buttons on diff hunks.", "是否在差异块上显示暂存和还原按钮。")),
    toggle(.integration, "git.remote_avatars", false, title("Load Remote Author Avatars", "加载远程作者头像"), title("In trusted projects, send the repository name and visible commit hashes to supported public Git hosts to load author avatars. Does not send local email addresses or credentials.", "在受信任的项目中，将仓库名称和可见提交的哈希发送给受支持的公共 Git 托管服务，以加载作者头像。不发送本地邮箱或凭据。")),
};

const Group = enum { integration, gutter, inline_blame, blame, graph, branch_picker, file_diff, hunks };
fn title(en: []const u8, zh: []const u8) E.Title {
    return .{ .en = en, .zh = zh };
}
fn option(json: []const u8, en: []const u8, zh: []const u8) E.Choice {
    return .{ .json = json, .title = title(en, zh) };
}
fn field(group: Group, path: []const u8, kind: E.Kind, default: ?E.Value, name: E.Title, detail: E.Title) E.Field {
    return .{ .group = base + @backingInt(group), .path = path, .scope = .global, .kind = kind, .default = default, .title = name, .detail = detail };
}
fn toggle(group: Group, path: []const u8, default: bool, name: E.Title, detail: E.Title) E.Field {
    return field(group, path, .toggle, .{ .flag = default }, name, detail);
}
fn number(group: Group, path: []const u8, default: f32, min: f32, max: f32, step: f32, name: E.Title, detail: E.Title) E.Field {
    return field(group, path, .{ .number = .{ .min = min, .max = max, .step = step, .integer = true } }, .{ .number = default }, name, detail);
}
fn choice(group: Group, path: []const u8, choices: []const E.Choice, default: E.Value, name: E.Title, detail: E.Title) E.Field {
    return field(group, path, .{ .choice = choices }, default, name, detail);
}

pub fn groupIndex(f: *const E.Field) ?usize {
    return if (f.group >= base and f.group < base + groups.len) f.group - base else null;
}
