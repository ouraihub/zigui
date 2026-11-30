"""Generates app/autocode/contracts/editor_settings_data.zig from the Rust reference.

Inputs (Rust Autocode checkout): crates/settings_ui/src/page_data.rs (editor_page and
language_settings_data), assets/locales/zh-CN/strings/settings_ui.json and
assets/settings/default.json. Usage: python tools/editor_settings_gen.py <autocode-root>
"""
import json
import re
import sys

ROOT = sys.argv[1]
OUT = "app/autocode/contracts/editor_settings_data.zig"

zh = json.load(open(f"{ROOT}/assets/locales/zh-CN/strings/settings_ui.json", encoding="utf-8"))
values_zh = {k[len("setting value|"):]: v for k, v in zh.items() if k.startswith("setting value|")}
lines = open(f"{ROOT}/crates/settings_ui/src/page_data.rs", encoding="utf-8").read().split("\n")


def span(name, end_marker):
    start = next(i for i, l in enumerate(lines) if l.startswith(f"fn {name}(") or l.startswith(f"pub(crate) fn {name}("))
    end = next(i for i in range(start + 1, len(lines)) if lines[i].startswith(end_marker))
    return "\n".join(lines[start:end])


text = span("editor_page", "fn languages_and_tools_page") + "\n" + span("language_settings_data", "pub(crate) fn non_editor_language_settings_data")


def jsonc(raw):
    out, i, in_str = [], 0, False
    while i < len(raw):
        ch = raw[i]
        if in_str:
            out.append(ch)
            if ch == "\\":
                out.append(raw[i + 1])
                i += 2
                continue
            if ch == '"':
                in_str = False
        elif ch == '"':
            in_str = True
            out.append(ch)
        elif raw.startswith("//", i):
            while i < len(raw) and raw[i] != "\n":
                i += 1
            continue
        else:
            out.append(ch)
        i += 1
    return json.loads(re.sub(r",(\s*[}\]])", r"\1", "".join(out)))


defaults = jsonc(open(f"{ROOT}/assets/settings/default.json", encoding="utf-8").read())
unescape = lambda s: s.replace('\\"', '"').replace("\\n", "\n")
token = re.compile(
    r'SectionHeader\(n!\(\s*"([^"]+)"\s*\)\)|title:\s*n!\(\s*"([^"]+)"\s*,?\s*\)|'
    r'description:\s*n!\(\s*"((?:[^"\\]|\\.)*)"\s*,?\s*\)|json_path:\s*Some\(\s*"([^"]+)"\s*,?\s*\)|(\.unimplemented\(\))'
)

groups, fields, current = [], [], None
for m in token.finditer(text):
    header, title, desc, path, unimplemented = m.groups()
    if header:
        groups.append(header)
        current = None
    elif title:
        current = {"en": title, "group": len(groups) - 1}
    elif desc is not None and current is not None:
        current["detail"] = unescape(desc)
    elif path and current is not None:
        current["path"] = path
        fields.append(current)
        current = None
    elif unimplemented and fields:
        fields[-1]["json"] = True

# Value types from settings_content; anything not listed is a boolean toggle.
CHOICES = {
    "autosave": ["off", "after_delay", "on_focus_change", "on_window_change"],
    "double_click_in_multibuffer": ["select", "open"],
    "diff_view_style": ["unified", "split"],
    "scroll_beyond_last_line": ["off", "one_page", "vertical_scroll_margin"],
    "snippet_sort_order": ["top", "inline", "bottom", "none"],
    "relative_line_numbers": ["disabled", "enabled", "wrapped"],
    "gutter.git_gutter_width": ["default", "custom"],
    "scrollbar.show": ["auto", "system", "always", "never"],
    "scrollbar.diagnostics": ["all", "information", "warning", "error", "none"],
    "minimap.show": ["auto", "always", "never"],
    "minimap.display_in": ["all_editors", "active_editor"],
    "minimap.thumb": ["hover", "always"],
    "minimap.thumb_border": ["full", "left_open", "right_open", "left_only", "none"],
    "minimap.current_line_highlight": ["none", "gutter", "line", "all"],
    "auto_indent": ["syntax_aware", "preserve_indent", "none"],
    "soft_wrap": ["none", "prefer_line", "editor_width", "bounded"],
    "allow_rewrap": ["in_comments", "in_selections", "anywhere"],
    "indent_guides.coloring": ["disabled", "fixed", "indent_aware"],
    "indent_guides.background_coloring": ["disabled", "indent_aware"],
    "format_on_save": ["on", "off", "modifications", "modifications_if_available"],
    "line_ending": ["detect", "prefer_lf", "prefer_crlf", "enforce_lf", "enforce_crlf"],
    "show_whitespaces": ["selection", "none", "all", "boundary", "trailing"],
    "completions.words": ["enabled", "fallback", "disabled"],
    "completion_menu_scrollbar": ["auto", "system", "always", "never"],
    "completion_detail_alignment": ["left", "right"],
    "completion_menu_item_kind": ["off", "symbol"],
    "image_viewer.unit": ["binary", "decimal"],
    "code_lens": ["off", "on", "menu"],
    "lsp_document_colors": ["none", "inlay", "border", "background"],
}
ENUM_NAMES = {
    "autosave": "Autosave", "double_click_in_multibuffer": "DoubleClick", "diff_view_style": "DiffViewStyle",
    "scroll_beyond_last_line": "ScrollBeyondLastLine", "snippet_sort_order": "SnippetSortOrder",
    "relative_line_numbers": "RelativeLineNumbers", "gutter.git_gutter_width": "GitGutterWidth",
    "scrollbar.show": "ShowScrollbar", "scrollbar.diagnostics": "ScrollbarDiagnostics", "minimap.show": "ShowMinimap",
    "minimap.display_in": "DisplayIn", "minimap.thumb": "MinimapThumb", "minimap.thumb_border": "MinimapThumbBorder",
    "minimap.current_line_highlight": "LineHighlight", "auto_indent": "AutoIndent", "soft_wrap": "SoftWrap",
    "allow_rewrap": "Rewrap", "indent_guides.coloring": "IndentGuideColoring",
    "indent_guides.background_coloring": "IndentGuideBackground", "format_on_save": "FormatOnSave",
    "line_ending": "LineEnding", "show_whitespaces": "ShowWhitespace", "completions.words": "WordsCompletion",
    "completion_menu_scrollbar": "ShowScrollbar", "completion_detail_alignment": "DetailAlignment",
    "completion_menu_item_kind": "ItemKind", "image_viewer.unit": "ImageUnit", "code_lens": "CodeLens",
    "lsp_document_colors": "DocumentColors",
}
# (min, max, step, integer). Ranges follow the Rust field types and their clamps.
NUMBERS = {
    "autosave.after_delay.milliseconds": (0, 60000, 100, True),
    "expand_excerpt_lines": (0, 1000, 1, True), "excerpt_context_lines": (0, 1000, 1, True),
    "outline_panel.expand_outlines_with_depth": (0, 1000, 1, True), "minimum_split_diff_width": (0, 1000, 1, False),
    "vertical_scroll_margin": (0, 100, 1, False), "horizontal_scroll_margin": (0, 100, 1, False),
    "scroll_sensitivity": (0.1, 10, 0.1, False), "fast_scroll_sensitivity": (0.1, 20, 0.1, False),
    "hover_popover_delay": (0, 10000, 50, True), "hover_popover_hiding_delay": (0, 10000, 50, True),
    "drag_and_drop_selection.delay": (0, 10000, 50, True), "gutter.min_line_number_digits": (0, 20, 1, True),
    "gutter.git_gutter_width.custom": (1, 20, 1, False), "minimap.max_width_columns": (1, 1000, 1, True),
    "tab_size": (1, 16, 1, True), "preferred_line_length": (1, 1000, 1, True),
    "indent_guides.line_width": (1, 10, 1, True), "indent_guides.active_line_width": (1, 10, 1, True),
    "completions.words_min_length": (0, 100, 1, True), "inlay_hints.edit_debounce_ms": (0, 10000, 50, True),
    "inlay_hints.scroll_debounce_ms": (0, 10000, 50, True), "modeline_lines": (0, 100, 1, True),
    "markdown_preview.max_width": (100, 4000, 10, False), "drop_target_size": (0, 0.5, 0.05, False),
}
PATHS = {
    "autosave$": "autosave", "scrollbar": "scrollbar.show", "gutter.git_gutter_width$": "gutter.git_gutter_width",
    "gutter.git_gutter_width": "gutter.git_gutter_width.custom",
    "languages.$(language).editor.middle_click_paste": "middle_click_paste",
    "languages.$(language).jsx_tag_auto_close": "languages.$(language).jsx_tag_auto_close.enabled",
}
IDS = {
    "autosave.after_delay.milliseconds": "autosave_delay", "gutter.git_gutter_width.custom": "git_gutter_custom_width",
    "outline_panel.expand_outlines_with_depth": "expand_outlines_with_depth", "jsx_tag_auto_close.enabled": "jsx_tag_auto_close",
    "markdown_preview.open_markdown_files_in_preview": "open_markdown_in_preview",
    "markdown_preview.limit_content_width": "markdown_limit_width", "markdown_preview.max_width": "markdown_max_width",
}
WHEN = {"autosave_delay": ("autosave", 1), "git_gutter_custom_width": ("gutter_git_gutter_width", 1)}
FIXED_DEFAULTS = {"autosave.after_delay.milliseconds": 1000, "gutter.git_gutter_width.custom": 3}
UPPER = {"lf": "LF", "crlf": "CRLF"}


def zstr(s):
    return json.dumps(s, ensure_ascii=False)


ZIG_KEYWORDS = {"inline", "error", "align", "and", "or", "test", "union", "struct", "enum", "fn", "for", "if", "else", "while", "var", "const", "return", "switch", "try", "catch", "defer", "async", "await", "export", "extern", "packed", "pub", "resume", "suspend", "threadlocal", "unreachable", "usingnamespace", "volatile", "anytype", "anyframe", "asm", "break", "continue", "comptime", "errdefer", "noalias", "noinline", "nosuspend", "opaque", "orelse", "linksection", "callconv", "allowzero", "addrspace"}


def zident(name):
    return f'@"{name}"' if name in ZIG_KEYWORDS else name


def label(name):
    return " ".join(UPPER.get(w, w.capitalize()) for w in name.split("_"))


def lookup(path):
    cur = defaults
    for part in path.split("."):
        if not isinstance(cur, dict) or part not in cur:
            return None
        cur = cur[part]
    return cur


enums, rows = {}, []
for f in fields:
    raw = PATHS.get(f["path"], f["path"])
    scope = "language" if raw.startswith("languages.$(language).") else "global"
    path = raw.replace("languages.$(language).", "")
    if path.startswith("editor."):
        path = path[len("editor."):]
    ident = IDS.get(path, path.replace(".", "_"))
    if f.get("json"):
        kind = ".json"
        default = "null"
    elif path in CHOICES:
        names = CHOICES[path]
        enum = ENUM_NAMES[path]
        enums[enum] = names
        kind = f".{{ .choice = &{enum.lower()}_choices }}"
        value = lookup(path)
        if isinstance(value, dict):
            value = next(iter(value))
        default = "null" if value is None else f".{{ .choice = {names.index(value)} }}"
    elif path in NUMBERS:
        lo, hi, step, integer = NUMBERS[path]
        kind = f".{{ .number = .{{ .min = {lo}, .max = {hi}, .step = {step}, .integer = {str(integer).lower()} }} }}"
        value = FIXED_DEFAULTS.get(path, lookup(path))
        default = f".{{ .number = {value} }}"
    else:
        value = lookup(path)
        assert isinstance(value, bool), (path, value)
        kind = ".toggle"
        default = f".{{ .flag = {str(value).lower()} }}"
    when = WHEN.get(ident)
    when_text = f", .when = .{{ .id = .{when[0]}, .choice = {when[1]} }}" if when else ""
    detail = f.get("detail", "")
    rows.append((ident, f".{{ .group = {f['group']}, .path = {zstr(path)}, .scope = .{scope}, .kind = {kind}, .default = {default}, "
                 f".title = .{{ .en = {zstr(f['en'])}, .zh = {zstr(zh[f['en']])} }}, "
                 f".detail = .{{ .en = {zstr(detail)}, .zh = {zstr(zh.get(detail, detail) if detail else '')} }}{when_text} }},"))

assert len({r[0] for r in rows}) == len(rows), "duplicate ids"
out = [
    "//! Generated by tools/editor_settings_gen.py from the Rust Autocode settings_ui editor page,",
    "//! its zh-CN strings and assets/settings/default.json. Do not edit by hand.",
    'const Title = @import("editor_settings.zig").Title;',
    'const Field = @import("editor_settings.zig").Field;',
    'const Choice = @import("editor_settings.zig").Choice;',
    "",
    "pub const Id = enum {",
    *[f"    {ident}," for ident, _ in rows],
    "};",
    "",
]
for enum, names in enums.items():
    out.append(f"pub const {enum} = enum {{ {', '.join(zident(n) for n in names)} }};")
    labels = ", ".join(f".{{ .json = {zstr(n)}, .title = .{{ .en = {zstr(label(n))}, .zh = {zstr(values_zh[label(n)])} }} }}" for n in names)
    out.append(f"const {enum.lower()}_choices = [_]Choice{{ {labels} }};")
out += ["", "pub const groups = [_]Title{"]
out += [f"    .{{ .en = {zstr(g)}, .zh = {zstr(zh[g])} }}," for g in groups]
out += ["};", "", "pub const fields = [_]Field{"]
out += [f"    {row}" for _, row in rows]
out += ["};", ""]
open(OUT, "w", encoding="utf-8", newline="\n").write("\n".join(out))
print(f"{len(groups)} groups, {len(rows)} fields, {len(enums)} enums -> {OUT}")
