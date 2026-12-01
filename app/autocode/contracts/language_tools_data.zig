//! See the settings contract for inheritance rules.
//! Languages & Tools settings in reference order. JSON-only fields share the editor save path.
const E = @import("editor_settings.zig");
const base = @import("editor_settings_data.zig").groups.len;

pub const ids = [_][:0]const u8{
    "enable_language_server",                "language_servers",            "linked_edits",                  "go_to_definition_fallback",    "go_to_definition_scroll_strategy",
    "lsp_results_location",                  "semantic_tokens",             "document_folding_ranges",       "document_symbols",             "completions_lsp",
    "completions_lsp_fetch_timeout_ms",      "completions_lsp_insert_mode", "prettier_allowed",              "prettier_parser",              "prettier_plugins",
    "prettier_options",                      "file_type_associations",      "diagnostics_max_severity",      "diagnostics_include_warnings", "diagnostics_inline_enabled",
    "diagnostics_inline_update_debounce_ms", "diagnostics_inline_padding",  "diagnostics_inline_min_column", "diagnostics_lsp_pull_enabled", "diagnostics_lsp_pull_debounce_ms",
    "lsp_highlight_debounce",                "prettier_executable",
};
pub const LspInsertMode = enum { insert, replace, replace_subsequence, replace_suffix };
pub const DiagnosticSeverity = enum { off, @"error", warning, info, hint, all };

pub const Group = enum(u8) { lsp, completions, debuggers, prettier, file_types, diagnostics, inline_diagnostics, pull, highlights, languages };
pub const groups = [_]E.Title{
    title("LSP", "LSP"),
    title("LSP Completions", "LSP 补全"),
    title("Debuggers", "调试器"),
    title("Prettier", "Prettier"),
    title("File Types", "文件类型"),
    title("Diagnostics", "诊断"),
    title("Inline Diagnostics", "行内诊断"),
    title("LSP Pull Diagnostics", "LSP 拉取诊断"),
    title("LSP Highlights", "LSP 高亮"),
    title("Languages", "语言"),
};

pub fn inGroup(id: E.Id, group: usize) bool {
    return if (id == .debuggers) group == @backingInt(Group.debuggers) else E.field(id).group == base + group;
}

pub const fields = [_]E.Field{
    toggle(.lsp, "enable_language_server", .language, true, title("Enable Language Server", "启用语言服务器"), title("Use an approved language server for code intelligence.", "使用已批准的语言服务器提供代码智能功能。")),
    json(.lsp, "language_servers", .language, title("Language Servers", "语言服务器"), title("Ordered declared server IDs; `...` keeps defaults and `!id` excludes a server. The first match is used.", "按顺序填写已声明的服务器 ID；`...` 保留默认项，`!id` 排除服务器。使用首个匹配项。"), .{ .names = &.{"..."} }),
    toggle(.lsp, "linked_edits", .language, true, title("Linked Edits", "联动编辑"), title("Mirror identifier edits in matching ranges reported by the language server.", "同步编辑语言服务器提供的匹配标识符。")),
    choice(.lsp, "go_to_definition_fallback", .global, &.{ option("none", "None", "无"), option("find_all_references", "Find All References", "查找所有引用") }, 1, title("Go To Definition Fallback", "转到定义的回退操作"), title("What to do when a definition is not found.", "找不到定义时采取的操作。")),
    choice(.lsp, "go_to_definition_scroll_strategy", .global, &.{ option("center", "Center", "居中"), option("minimum", "Minimum", "最少滚动"), option("top", "Top", "顶部"), option("preserve", "Preserve", "保留位置") }, 0, title("Go To Definition Scroll Strategy", "转到定义的滚动策略"), title("Where to place a definition or reference in the editor viewport.", "设置定义或引用在编辑器视口中的位置。")),
    choice(.lsp, "lsp_results_location", .global, &.{ option("multi_buffer", "Multibuffer", "多缓冲区"), option("picker", "Picker", "选择器") }, 0, title("LSP Results Location", "LSP 结果位置"), title("Where to display results with multiple locations.", "在何处显示含有多个位置的结果。")),
    choice(.lsp, "semantic_tokens", .language, &.{ option("off", "Off", "关"), option("combined", "Combined", "混合"), option("full", "Full", "完全") }, 0, title("Semantic Tokens", "语义标记"), title("How LSP semantic tokens interact with syntax highlighting.", "LSP 语义标记与语法高亮的组合方式。")),
    choice(.lsp, "document_folding_ranges", .language, &on_off, 0, title("Document Folding Ranges", "文档折叠范围"), title("Prefer folding ranges from the language server.", "优先使用语言服务器提供的折叠范围。")),
    choice(.lsp, "document_symbols", .language, &on_off, 0, title("Document Symbols", "文档符号"), title("Use the language server as the source for outline symbols.", "使用语言服务器提供大纲符号。")),
    toggle(.completions, "completions.lsp", .language, true, title("Enabled", "启用"), title("Fetch LSP completions without affecting local word suggestions.", "获取 LSP 补全，不影响本地单词建议。")),
    number(.completions, "completions.lsp_fetch_timeout_ms", .language, 0, 60_000, 50, title("Fetch Timeout (milliseconds)", "获取超时（毫秒）"), title("Stop waiting for this completion response after the specified time. Zero does not add a deadline.", "超过指定时间后不再等待这次补全响应。0 表示不额外设置期限。")),
    choice(.completions, "completions.lsp_insert_mode", .language, &.{ option("insert", "Insert", "插入"), option("replace", "Replace", "替换"), option("replace_subsequence", "Replace Subsequence", "替换子序列"), option("replace_suffix", "Replace Suffix", "替换后缀") }, 3, title("Insert Mode", "插入模式"), title("How a plain-text LSP completion replaces text around the caret.", "接受纯文本 LSP 补全时，如何替换光标周围的文本。")),
    toggle(.prettier, "prettier.allowed", .language, false, title("Allowed", "允许"), title("Allow formatting with Prettier for this language.", "允许对此语言使用 Prettier 格式化。")),
    json(.prettier, "prettier.parser", .language, title("Parser", "解析器"), title("Preferred Prettier parser name.", "首选 Prettier 解析器名称。"), null),
    json(.prettier, "prettier.plugins", .language, title("Plugins", "插件"), title("This build runs only built-in Prettier parsers. A nonempty plugin list prevents Prettier from running.", "此版本仅使用 Prettier 内置解析器。插件列表非空时不会运行 Prettier。"), null),
    json(.prettier, "prettier.options", .language, title("Options", "选项"), title("Default Prettier options, in package.json format.", "采用 package.json 格式的默认 Prettier 选项。"), null),
    json(.file_types, "file_type_associations", .global, title("File Type Associations", "文件类型关联"), title("Map registered languages to filenames or extension suffixes (such as `*.inc`).", "将已注册的语言映射到文件名或扩展名后缀（如 `*.inc`）。"), .{ .associations = &.{} }),
    choice(.diagnostics, "diagnostics_max_severity", .global, &.{ option("off", "Off", "关"), option("error", "Error", "错误"), option("warning", "Warning", "警告"), option("info", "Info", "信息"), option("hint", "Hint", "提示"), option("all", "All", "全部") }, 5, title("Max Severity", "诊断级别"), title("Filter which diagnostics the editor displays.", "筛选编辑器显示的诊断级别。")),
    toggle(.diagnostics, "diagnostics.include_warnings", .global, true, title("Include Warnings", "包含警告"), title("Include warnings in editor diagnostics.", "在编辑器诊断中显示警告。")),
    toggle(.inline_diagnostics, "diagnostics.inline.enabled", .global, false, title("Enabled", "启用"), title("Show diagnostic messages alongside the source line.", "在源代码行旁显示诊断消息。")),
    number(.inline_diagnostics, "diagnostics.inline.update_debounce_ms", .global, 150, 60_000, 25, title("Update Debounce (milliseconds)", "更新防抖（毫秒）"), title("Delay before showing inline diagnostics after an update.", "收到更新后，延迟显示行内诊断的时间。")),
    number(.inline_diagnostics, "diagnostics.inline.padding", .global, 4, 64, 1, title("Padding", "间距"), title("Space in em between the source line and the message.", "源代码行与诊断消息之间的距离，单位为 em。")),
    number(.inline_diagnostics, "diagnostics.inline.min_column", .global, 0, 4096, 1, title("Minimum Column", "最小列"), title("Earliest column for an inline diagnostic.", "行内诊断消息可以开始显示的最小列。")),
    toggle(.pull, "diagnostics.lsp_pull_diagnostics.enabled", .global, true, title("Enabled", "启用"), title("Request diagnostics from language servers that support pulling them.", "向支持拉取诊断的语言服务器请求诊断。")),
    number(.pull, "diagnostics.lsp_pull_diagnostics.debounce_ms", .global, 50, 60_000, 25, title("Debounce (milliseconds)", "防抖（毫秒）"), title("Minimum wait before pulling diagnostics. Zero disables the delay.", "拉取诊断前的最短等待时间。0 表示无延迟。")),
    number(.highlights, "lsp_highlight_debounce", .global, 75, 60_000, 25, title("Debounce (milliseconds)", "防抖（毫秒）"), title("Delay before querying document highlights from the language server.", "向语言服务器查询文档高亮前的延迟。")),
    json(.prettier, "prettier.executable", .global, title("Approved Executable", "已批准的可执行文件"), title("Set {path, sha256} for a standalone Prettier executable outside the workspace.", "填写 {path, sha256}，指定工作区之外的独立 Prettier 可执行文件。"), null),
};

const on_off = [_]E.Choice{ option("off", "Off", "关"), option("on", "On", "开") };

fn title(en: []const u8, zh: []const u8) E.Title {
    return .{ .en = en, .zh = zh };
}

fn option(name: []const u8, en: []const u8, zh: []const u8) E.Choice {
    return .{ .json = name, .title = title(en, zh) };
}

fn field(group: Group, path: []const u8, scope: E.Scope, kind: E.Kind, default: ?E.Value, name: E.Title, detail: E.Title) E.Field {
    return .{ .group = base + @backingInt(group), .path = path, .scope = scope, .kind = kind, .default = default, .title = name, .detail = detail };
}

fn toggle(group: Group, path: []const u8, scope: E.Scope, default: bool, name: E.Title, detail: E.Title) E.Field {
    return field(group, path, scope, .toggle, .{ .flag = default }, name, detail);
}

fn choice(group: Group, path: []const u8, scope: E.Scope, options: []const E.Choice, default: u8, name: E.Title, detail: E.Title) E.Field {
    return field(group, path, scope, .{ .choice = options }, .{ .choice = default }, name, detail);
}

fn number(group: Group, path: []const u8, scope: E.Scope, default: f32, max: f32, step: f32, name: E.Title, detail: E.Title) E.Field {
    return field(group, path, scope, .{ .number = .{ .min = 0, .max = max, .step = step, .integer = true } }, .{ .number = default }, name, detail);
}

fn json(group: Group, path: []const u8, scope: E.Scope, name: E.Title, detail: E.Title, default: ?E.Value) E.Field {
    return field(group, path, scope, .json, default, name, detail);
}
