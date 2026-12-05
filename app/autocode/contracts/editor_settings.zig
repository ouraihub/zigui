//! Editor page settings from the Rust reference: field metadata and effective values.
//! Language-scoped fields read a per-language override, then the global value, then the default.
const std = @import("std");
const data = @import("editor_settings_data.zig");
pub const language_tools = @import("language_tools_data.zig");
pub const search_files = @import("search_files_data.zig");
pub const window_layout = @import("window_layout_data.zig");
pub const panels = @import("panels_data.zig");
pub const debugger = @import("debugger_data.zig");
pub const version_control = @import("version_control_data.zig");
pub const agent_chat = @import("agent_chat_data.zig");
pub const WindowDecorations = window_layout.WindowDecorations;
const base_ids = @typeInfo(data.Id).@"enum".field_names;
const id_names = base_ids[0..base_ids.len].* ++ language_tools.ids ++ search_files.ids ++ window_layout.ids ++ panels.ids ++ debugger.ids ++ version_control.ids ++ agent_chat.ids;

pub const Id = @Enum(u16, .exhaustive, &id_names, &std.simd.iota(u16, id_names.len));
pub const groups = data.groups;
pub const fields = data.fields ++ language_tools.fields ++ search_files.fields ++ window_layout.fields ++ panels.fields ++ debugger.fields ++ version_control.fields ++ agent_chat.fields;
pub const count = fields.len;
comptime {
    if (base_ids.len != data.fields.len or language_tools.ids.len != language_tools.fields.len or search_files.ids.len != search_files.fields.len or window_layout.ids.len != window_layout.fields.len or panels.ids.len != panels.fields.len or debugger.ids.len != debugger.fields.len or version_control.ids.len != version_control.fields.len or agent_chat.ids.len != agent_chat.fields.len)
        @compileError("editor settings IDs and fields must stay in sync");
}

pub const Autosave = data.Autosave;
pub const ScrollBeyondLastLine = data.ScrollBeyondLastLine;
pub const RelativeLineNumbers = data.RelativeLineNumbers;
pub const ShowScrollbar = data.ShowScrollbar;
pub const ScrollbarDiagnostics = data.ScrollbarDiagnostics;
pub const ShowMinimap = data.ShowMinimap;
pub const DisplayIn = data.DisplayIn;
pub const MinimapThumb = data.MinimapThumb;
pub const MinimapThumbBorder = data.MinimapThumbBorder;
pub const LineHighlight = data.LineHighlight;
pub const AutoIndent = data.AutoIndent;
pub const SoftWrap = data.SoftWrap;
pub const LineEnding = data.LineEnding;
pub const ShowWhitespace = data.ShowWhitespace;
pub const IndentGuideColoring = data.IndentGuideColoring;
pub const IndentGuideBackground = data.IndentGuideBackground;
pub const WordsCompletion = data.WordsCompletion;
pub const DetailAlignment = data.DetailAlignment;
pub const ItemKind = data.ItemKind;
pub const FormatOnSave = data.FormatOnSave;
pub const CodeLens = data.CodeLens;
pub const DocumentColors = data.DocumentColors;
pub const ImageUnit = data.ImageUnit;
pub const DoubleClick = data.DoubleClick;
pub const LspInsertMode = language_tools.LspInsertMode;
pub const DiagnosticSeverity = language_tools.DiagnosticSeverity;
pub const GitGutter = version_control.GitGutter;
pub const InlineBlameLocation = version_control.InlineBlameLocation;
pub const GraphDateFormat = version_control.GraphDateFormat;
pub const HunkStyle = version_control.HunkStyle;
pub const DiffBase = version_control.DiffBase;
pub const PathStyle = version_control.PathStyle;

pub const Title = struct { en: []const u8, zh: []const u8 };
pub const Choice = struct { json: []const u8, title: Title };
pub const Number = struct { min: f32, max: f32, step: f32, integer: bool };
/// `json` fields are edited in settings.json only, as in the reference.
pub const Kind = union(enum) { toggle, choice: []const Choice, number: Number, text, json };
pub const Association = struct { language: []const u8, patterns: []const []const u8 };
pub const FormatterExecutable = struct { path: []const u8, sha256: [32]u8 };
pub const Value = union(enum) {
    flag: bool,
    choice: u8,
    number: f32,
    glyph: []const u8,
    columns: []const u16,
    names: []const []const u8,
    associations: []const Association,
    text: []const u8,
    json: std.json.Value,
    formatter_executable: FormatterExecutable,
};
pub const Scope = enum { global, language };
/// Shown only while the parent choice field has this value (variant payloads).
pub const When = struct { id: Id, choice: u8 };

pub const Field = struct {
    group: u8,
    /// Dotted JSON path. Global and default language values live at the settings root;
    /// overrides live under `languages.<name>`.
    path: []const u8,
    scope: Scope,
    kind: Kind,
    /// Null inherits another setting (for example the minimap's line highlight).
    default: ?Value,
    title: Title,
    detail: Title,
    when: ?When = null,
};

pub fn field(id: Id) *const Field {
    return &fields[@backingInt(id)];
}

/// Settings with a native runtime in this build. The page shows the others as not yet
/// supported (still editable in settings.json) instead of implying they take effect.
pub const available = blk: {
    @setEvalBranchQuota(4000);
    break :blk std.EnumSet(Id).initMany(&.{
        .tab_size,                              .hard_tabs,                          .auto_indent,                         .auto_indent_on_paste,
        .soft_wrap,                             .preferred_line_length,              .show_wrap_guides,                    .autosave,
        .autosave_delay,                        .remove_trailing_whitespace_on_save, .ensure_final_newline_on_save,        .line_ending,
        .use_autoclose,                         .use_auto_surround,                  .always_treat_brackets_as_autoclosed, .extend_comment_on_newline,
        .middle_click_paste,                    .gutter_line_numbers,                .relative_line_numbers,               .gutter_min_line_number_digits,
        .scrollbar_show,                        .scrollbar_axes_horizontal,          .scrollbar_axes_vertical,             .scrollbar_cursors,
        .scrollbar_selected_text,               .scrollbar_diagnostics,              .scroll_beyond_last_line,             .vertical_scroll_margin,
        .horizontal_scroll_margin,              .scroll_sensitivity,                 .fast_scroll_sensitivity,             .autoscroll_on_clicks,
        .mouse_wheel_zoom,                      .indent_guides_enabled,              .indent_guides_line_width,            .indent_guides_active_line_width,
        .indent_guides_coloring,                .indent_guides_background_coloring,  .show_whitespaces,                    .colorize_brackets,
        .markdown_limit_width,                  .markdown_max_width,                 .hover_popover_enabled,               .hover_popover_delay,
        .hover_popover_sticky,                  .hover_popover_hiding_delay,         .auto_signature_help,                 .show_signature_help_after_edits,
        .show_completions_on_input,             .completions_words,                  .completions_words_min_length,        .show_completion_documentation,
        .format_on_save,                        .toolbar_code_actions,               .inlay_hints_enabled,                 .inlay_hints_show_type_hints,
        .inlay_hints_show_parameter_hints,      .inlay_hints_show_other_hints,       .inlay_hints_show_background,         .inlay_hints_edit_debounce_ms,
        .inlay_hints_scroll_debounce_ms,        .lsp_document_colors,                .code_lens,                           .drag_and_drop_selection_enabled,
        .drag_and_drop_selection_delay,         .gutter_bookmarks,                   .gutter_folds,                        .sticky_scroll_enabled,
        .minimap_show,                          .minimap_display_in,                 .minimap_thumb,                       .minimap_thumb_border,
        .minimap_current_line_highlight,        .minimap_max_width_columns,          .toolbar_breadcrumbs,                 .toolbar_quick_actions,
        .toolbar_selections_menu,               .diff_view_style,                    .minimum_split_diff_width,            .word_diff_enabled,
        .image_viewer_unit,                     .open_markdown_in_preview,           .excerpt_context_lines,               .expand_excerpt_lines,
        .completion_menu_scrollbar,             .completion_detail_alignment,        .completion_menu_item_kind,           .wrap_guides,
        .whitespace_map_space,                  .whitespace_map_tab,                 .double_click_in_multibuffer,         .enable_language_server,
        .language_servers,                      .file_type_associations,             .completions_lsp,                     .completions_lsp_fetch_timeout_ms,
        .completions_lsp_insert_mode,           .diagnostics_max_severity,           .diagnostics_include_warnings,        .diagnostics_inline_enabled,
        .diagnostics_inline_update_debounce_ms, .diagnostics_inline_padding,         .diagnostics_inline_min_column,       .linked_edits,
        .go_to_definition_fallback,             .go_to_definition_scroll_strategy,   .lsp_results_location,                .semantic_tokens,
        .document_folding_ranges,               .document_symbols,                   .lsp_highlight_debounce,              .diagnostics_lsp_pull_enabled,
        .diagnostics_lsp_pull_debounce_ms,      .prettier_allowed,                   .prettier_parser,                     .prettier_options,
        .prettier_executable,                   .debuggers,                          .search_whole_word,                   .search_case_sensitive,
        .use_smartcase_search,                  .search_include_ignored,             .search_regex,                        .search_wrap,
        .search_center_on_match,                .search_on_type,                     .seed_search_query_from_cursor,       .finder_include_ignored,
        .finder_file_icons,                     .finder_skip_active,                 .file_scan_exclusions,                .file_scan_inclusions,
        .file_scan_depth,                       .scan_symlinks,                      .restore_on_file_reopen,              .close_on_file_delete,
        .debugger_stepping_granularity,         .debugger_save_breakpoints,          .debugger_timeout,                    .debugger_log_dap_communications,
        .debugger_format_dap_log_messages,      .git_disable_git,                    .git_enable_status,                   .git_enable_diff,
        .git_git_gutter,                        .git_gutter_debounce,                .git_inline_blame_enabled,            .git_inline_blame_location,
        .git_inline_blame_delay_ms,             .git_inline_blame_padding,           .git_inline_blame_min_column,         .git_inline_blame_show_commit_summary,
        .git_blame_show_avatar,                 .git_branch_picker_show_author_name, .git_graph_date_format,               .git_file_diff_show_full_file,
        .git_hunk_style,                        .git_diff_base,                      .git_path_style,                      .git_show_stage_restore_buttons,
        .git_remote_avatars,
    }).unionWith(std.EnumSet(Id).initMany(&layout_available)).unionWith(std.EnumSet(Id).initMany(&panels.available)).unionWith(std.EnumSet(Id).initMany(&agent_chat.available));
};

const layout_available = blk: {
    var ids: [window_layout.ids.len - 2]Id = undefined;
    var i: usize = 0;
    for (window_layout.ids) |name| {
        const id = @field(Id, name);
        if (id == .use_system_window_tabs or id == .fullscreen_mode) continue;
        ids[i] = id;
        i += 1;
    }
    break :blk ids;
};

/// A null value clears the setting at its scope so it inherits again.
pub const Change = struct { id: Id, language: ?[]const u8 = null, value: ?Value };

pub const Override = struct { name: []const u8, values: [count]?Value = @splat(null) };

/// Borrows language names from the config that owns it.
pub const Settings = struct {
    global: [count]?Value = @splat(null),
    languages: []const Override = &.{},

    /// The explicit value at this scope, without inheritance.
    pub fn explicit(self: *const Settings, id: Id, language: ?[]const u8) ?Value {
        if (language) |name| {
            if (field(id).scope == .global) return self.global[@backingInt(id)];
            const values = self.override(name) orelse return null;
            return values[@backingInt(id)];
        }
        return self.global[@backingInt(id)];
    }

    pub fn get(self: *const Settings, id: Id, language: ?[]const u8) ?Value {
        if (language) |name| if (field(id).scope == .language) if (self.override(name)) |values| {
            if (values[@backingInt(id)]) |value| return value;
        };
        return self.global[@backingInt(id)] orelse field(id).default;
    }

    pub fn flag(self: *const Settings, id: Id, language: ?[]const u8) bool {
        return self.get(id, language).?.flag;
    }

    pub fn number(self: *const Settings, id: Id, language: ?[]const u8) f32 {
        return self.get(id, language).?.number;
    }

    pub fn choice(self: *const Settings, comptime E: type, id: Id, language: ?[]const u8) E {
        return @fromBackingInt(@intCast(self.get(id, language).?.choice));
    }

    fn override(self: *const Settings, name: []const u8) ?*const [count]?Value {
        for (self.languages) |*entry| if (std.mem.eql(u8, entry.name, name)) return &entry.values;
        return null;
    }
};
