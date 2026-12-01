//! Search & Files settings in reference order, with paths from the settings schema.
const E = @import("editor_settings.zig");
const base = @import("editor_settings_data.zig").groups.len + @import("language_tools_data.zig").groups.len;

pub const ids = [_][:0]const u8{
    "search_whole_word",      "search_case_sensitive", "use_smartcase_search", "search_include_ignored", "search_regex",         "search_wrap",     "search_center_on_match", "search_on_type",         "seed_search_query_from_cursor",
    "finder_include_ignored", "finder_file_icons",     "finder_skip_active",   "file_scan_exclusions",   "file_scan_inclusions", "file_scan_depth", "scan_symlinks",          "restore_on_file_reopen", "close_on_file_delete",
};
pub const Seed = enum { always, selection, never };
pub const IncludeIgnored = enum { smart, indexed, all };
pub const ScanSymlinks = enum { expanded, always };

const Group = enum(u8) { search, finder, scan };
pub const groups = [_]E.Title{ title("Search", "搜索"), title("File Finder", "文件查找器"), title("File Scan", "文件扫描") };

pub fn groupIndex(f: *const E.Field) ?usize {
    return if (f.group >= base and f.group < base + groups.len) f.group - base else null;
}

pub const fields = [_]E.Field{
    toggle(.search, "search.whole_word", false, title("Whole Word", "全字匹配"), title("Search for whole words by default.", "默认只匹配完整单词。")),
    toggle(.search, "search.case_sensitive", false, title("Case Sensitive", "区分大小写"), title("Match uppercase and lowercase letters exactly by default.", "默认精确匹配字母的大小写。")),
    toggle(.search, "use_smartcase_search", false, title("Use Smartcase Search", "智能大小写搜索"), title("Match case when the query contains uppercase letters.", "搜索词包含大写字母时区分大小写。")),
    toggle(.search, "search.include_ignored", false, title("Include Ignored", "包含忽略的文件"), title("Include gitignored files in search results by default.", "默认在搜索结果中包含 Git 忽略的文件。")),
    toggle(.search, "search.regex", false, title("Regex", "正则表达式"), title("Interpret the query as a regular expression by default.", "默认将搜索词解释为正则表达式。")),
    toggle(.search, "search_wrap", true, title("Search Wrap", "循环搜索"), title("Wrap around when navigating editor search results.", "在编辑器中循环浏览搜索结果。")),
    toggle(.search, "search.center_on_match", false, title("Center on Match", "居中显示匹配项"), title("Center the current match in the editor when navigating.", "浏览搜索结果时将当前匹配项置于编辑器中央。")),
    toggle(.search, "search.search_on_type", true, title("Search on Type", "输入时搜索"), title("Start project search while typing, without pressing Enter.", "输入时立即搜索项目，无需按回车。")),
    choice(.search, "seed_search_query_from_cursor", &.{ option("always", "Always", "始终"), option("selection", "Selection", "选中文本"), option("never", "Never", "从不") }, title("Seed Search Query From Cursor", "从光标填充搜索词"), title("Choose when to populate a new search from the selection or word under the cursor.", "选择何时使用选中文本或光标处的单词填充新搜索。")),
    choice(.finder, "file_finder.include_ignored", &.{ option("smart", "Smart", "智能"), option("indexed", "Indexed", "已索引"), option("all", "All", "全部") }, title("Include Ignored in Search", "查找时包含忽略的文件"), title("Choose which Git-ignored files to include in the file finder.", "选择文件查找器要包含哪些 Git 忽略的文件。")),
    toggle(.finder, "file_finder.file_icons", true, title("File Icons", "文件图标"), title("Show file icons in the file finder.", "在文件查找器中显示文件图标。")),
    toggle(.finder, "file_finder.skip_focus_for_active_in_search", true, title("Skip Focus For Active In Search", "跳过活动文件的焦点"), title("If the active file is the first result, focus the second result instead.", "如果活动文件是第一条结果，则聚焦第二条结果。")),
    field(.scan, "file_scan_exclusions", .json, .{ .names = &.{ "**/.git", "**/.svn", "**/.hg", "**/.jj", "**/.sl", "**/.repo", "**/CVS", "**/.DS_Store", "**/Thumbs.db", "**/.classpath", "**/.settings" } }, title("File Scan Exclusions", "文件扫描排除项"), title("Globs excluded from scanning, search, and the project tree. Exclusions take precedence.", "从扫描、搜索和项目树中排除匹配项。排除规则优先。")),
    field(.scan, "file_scan_inclusions", .json, .{ .names = &.{".env*"} }, title("File Scan Inclusions", "文件扫描包含项"), title("Globs included in scans even when Git ignores them.", "将匹配的文件纳入扫描，即使 Git 忽略了它们。")),
    field(.scan, "file_scan_depth", .{ .number = .{ .min = 0, .max = 256, .step = 1, .integer = true } }, .{ .number = 5 }, title("File Scan Depth", "文件扫描深度"), title("Depth at which directories outside Git repositories are indexed on demand. Zero removes this limit.", "达到指定深度后，Git 仓库之外的目录按需索引。0 表示不限制预扫描深度。")),
    choice(.scan, "scan_symlinks", &.{ option("expanded", "When Expanded", "展开时"), option("always", "Always", "始终") }, title("Scan Symbolic Links", "扫描符号链接"), title("Choose when to scan linked directories inside the workspace.", "选择何时扫描工作区内的符号链接目录。")),
    toggle(.scan, "restore_on_file_reopen", true, title("Restore File State", "恢复文件状态"), title("Restore the selection, scroll position, and folds when reopening a file in this workspace.", "在此工作区重开文件时恢复选区、滚动位置和折叠。")),
    toggle(.scan, "close_on_file_delete", false, title("Close on File Delete", "删除时关闭文件"), title("Automatically close deleted files without unsaved changes.", "自动关闭已删除且没有未保存修改的文件。")),
};

fn title(en: []const u8, zh: []const u8) E.Title {
    return .{ .en = en, .zh = zh };
}

fn option(name: []const u8, en: []const u8, zh: []const u8) E.Choice {
    return .{ .json = name, .title = title(en, zh) };
}

fn field(group: Group, path: []const u8, kind: E.Kind, default: E.Value, name: E.Title, detail: E.Title) E.Field {
    return .{ .group = base + @backingInt(group), .path = path, .scope = .global, .kind = kind, .default = default, .title = name, .detail = detail };
}

fn toggle(group: Group, path: []const u8, default: bool, name: E.Title, detail: E.Title) E.Field {
    return field(group, path, .toggle, .{ .flag = default }, name, detail);
}

fn choice(group: Group, path: []const u8, options: []const E.Choice, name: E.Title, detail: E.Title) E.Field {
    return field(group, path, .{ .choice = options }, .{ .choice = 0 }, name, detail);
}
