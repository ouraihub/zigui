//! Projects settings into the document field and its scrollbar markers.
const std = @import("std");
const ui = @import("zigui_ui");
const settings = @import("autocode_settings_contract");
const E = settings.editor;
const Options = ui.TextFieldOptions;

pub fn diagnostics(c: *ui.Context, prefs: *const E.Settings, items: []const @import("autocode_language_contract").State.Diagnostic) []const Options.Viewport.Marker {
    const mode = prefs.choice(E.ScrollbarDiagnostics, .scrollbar_diagnostics, null);
    if (mode == .none or items.len == 0) return &.{};
    const markers = c.alloc().alloc(Options.Viewport.Marker, items.len) catch @panic("out of memory");
    var n: usize = 0;
    for (items) |item| {
        const severity = @backingInt(item.severity);
        const threshold: u8 = switch (mode) {
            .all => 0,
            .information => 2,
            .warning => 3,
            .@"error" => 4,
            .none => unreachable,
        };
        if (severity < threshold) continue;
        markers[n] = .{ .line = item.line, .color = switch (item.severity) {
            .@"error" => c.theme.accent_pressed,
            .warning => c.theme.accent,
            else => c.theme.muted,
        } };
        n += 1;
    }
    std.mem.sortUnstable(Options.Viewport.Marker, markers[0..n], {}, struct {
        fn less(_: void, a: Options.Viewport.Marker, b: Options.Viewport.Marker) bool {
            return a.line < b.line;
        }
    }.less);
    return markers[0..n];
}

pub fn project(arena: std.mem.Allocator, opts: *Options, prefs: ?settings.EditorAppearance, editor: *const E.Settings, lang: ?[]const u8) void {
    opts.indent = .{
        .tab_size = @intFromFloat(editor.number(.tab_size, lang)),
        .hard_tabs = editor.flag(.hard_tabs, lang),
        .auto_indent = @fromBackingInt(@intCast(@backingInt(editor.choice(E.AutoIndent, .auto_indent, lang)))),
        .on_paste = editor.flag(.auto_indent_on_paste, lang),
        .line_comment_prefix = if (editor.flag(.extend_comment_on_newline, lang)) lineCommentPrefix(lang) else null,
    };
    opts.auto_close_brackets = editor.flag(.use_autoclose, lang);
    opts.auto_surround = editor.flag(.use_auto_surround, lang);
    opts.drag_selection_delay = if (editor.flag(.drag_and_drop_selection_enabled, null)) @intFromFloat(editor.number(.drag_and_drop_selection_delay, null)) else null;
    opts.bookmarks_label = if (editor.flag(.gutter_bookmarks, null)) "Bookmark" else null;
    opts.folds_label = if (editor.flag(.gutter_folds, null)) "Fold" else null;
    opts.always_treat_brackets_as_autoclosed = editor.flag(.always_treat_brackets_as_autoclosed, lang);
    opts.middle_click_paste = editor.flag(.middle_click_paste, lang);
    opts.viewport.line_numbers = if (editor.flag(.gutter_line_numbers, null)) switch (editor.choice(E.RelativeLineNumbers, .relative_line_numbers, null)) {
        .disabled => .absolute,
        .enabled => .relative,
        .wrapped => .wrapped,
    } else null;
    opts.viewport.min_digits = @intFromFloat(editor.number(.gutter_min_line_number_digits, null));
    opts.viewport.scroll = .{
        .beyond = switch (editor.choice(E.ScrollBeyondLastLine, .scroll_beyond_last_line, null)) {
            .off => .off,
            .one_page => .one_page,
            .vertical_scroll_margin => .margin,
        },
        .vertical_margin = editor.number(.vertical_scroll_margin, null),
        .horizontal_margin = editor.number(.horizontal_scroll_margin, null),
        .sensitivity = editor.number(.scroll_sensitivity, null),
        .fast_sensitivity = editor.number(.fast_scroll_sensitivity, null),
        .click_reveal = editor.flag(.autoscroll_on_clicks, null),
        .wheel_zoom = editor.flag(.mouse_wheel_zoom, null),
        .bars = switch (editor.choice(E.ShowScrollbar, .scrollbar_show, null)) {
            .never => .never,
            .always => .always,
            .system, .auto => .auto,
        },
        .horizontal = editor.flag(.scrollbar_axes_horizontal, null),
        .vertical = editor.flag(.scrollbar_axes_vertical, null),
        .cursors = editor.flag(.scrollbar_cursors, null),
        .selected_text = editor.flag(.scrollbar_selected_text, null),
    };
    opts.viewport.minimap = switch (editor.choice(E.ShowMinimap, .minimap_show, null)) {
        .never => null,
        .auto, .always => .{
            .show = switch (editor.choice(E.ShowMinimap, .minimap_show, null)) {
                .auto => .auto,
                .always => .always,
                .never => unreachable,
            },
            .display_in = switch (editor.choice(E.DisplayIn, .minimap_display_in, null)) {
                .all_editors => .all_editors,
                .active_editor => .active_editor,
            },
            .thumb = switch (editor.choice(E.MinimapThumb, .minimap_thumb, null)) {
                .hover => .hover,
                .always => .always,
            },
            .thumb_border = switch (editor.choice(E.MinimapThumbBorder, .minimap_thumb_border, null)) {
                .full => .full,
                .left_open => .left_open,
                .right_open => .right_open,
                .left_only => .left_only,
                .none => .none,
            },
            .current_line_highlight = if (editor.get(.minimap_current_line_highlight, null)) |value|
                @fromBackingInt(@intCast(value.choice))
            else if (prefs) |p| @fromBackingInt(@intCast(@backingInt(p.current_line_highlight))) else .none,
            .max_width_columns = @intFromFloat(editor.number(.minimap_max_width_columns, null)),
        },
    };
    opts.viewport.sticky.enabled = editor.flag(.sticky_scroll_enabled, null);
    opts.decorations = .{
        .indent = if (editor.flag(.indent_guides_enabled, lang)) .{
            .width = editor.number(.indent_guides_line_width, lang),
            .active_width = editor.number(.indent_guides_active_line_width, lang),
            .coloring = @fromBackingInt(@intCast(@backingInt(editor.choice(E.IndentGuideColoring, .indent_guides_coloring, lang)))),
            .background = editor.choice(E.IndentGuideBackground, .indent_guides_background_coloring, lang) == .indent_aware,
        } else null,
        .whitespace = @fromBackingInt(@intCast(@backingInt(editor.choice(E.ShowWhitespace, .show_whitespaces, lang)))),
        .space_marker = if (editor.get(.whitespace_map_space, lang)) |v| v.glyph else null,
        .tab_marker = if (editor.get(.whitespace_map_tab, lang)) |v| v.glyph else null,
        .brackets = editor.flag(.colorize_brackets, lang),
        .tab_size = opts.indent.?.tab_size,
    };
    const wrap = editor.choice(E.SoftWrap, .soft_wrap, lang);
    opts.wrap = wrap == .editor_width or wrap == .bounded;
    opts.wrap_column = if (wrap == .bounded) @intFromFloat(editor.number(.preferred_line_length, lang)) else null;
    if (prefs) |p| opts.appearance = .{
        .multi_cursor_modifier = @fromBackingInt(@intCast(@backingInt(p.multi_cursor_modifier))),
        .cursor_blink = p.cursor_blink,
        .cursor_animation = p.cursor_animation,
        .cursor_shape = @fromBackingInt(@intCast(@backingInt(p.cursor_shape))),
        .hide_mouse = @fromBackingInt(@intCast(@backingInt(p.hide_mouse))),
        .reduce_motion = p.reduce_motion,
        .current_line_highlight = @fromBackingInt(@intCast(@backingInt(p.current_line_highlight))),
        .selection_highlight = p.selection_highlight,
        .rounded_selection = p.rounded_selection,
        .minimum_contrast_for_highlights = p.minimum_contrast_for_highlights,
        .wrap_guides = p.wrap_guides,
    };
    if (editor.get(.wrap_guides, lang)) |guides| opts.appearance.wrap_guides = guides.columns;
    opts.appearance.show_wrap_guides = editor.flag(.show_wrap_guides, lang);
    if (opts.appearance.show_wrap_guides) if (opts.wrap_column) |column| {
        const guides = opts.appearance.wrap_guides;
        if (std.mem.indexOfScalar(u16, guides, column) == null) {
            const all = arena.alloc(u16, guides.len + 1) catch @panic("out of memory");
            @memcpy(all[0..guides.len], guides);
            all[guides.len] = column;
            opts.appearance.wrap_guides = all;
        }
    };
}

fn lineCommentPrefix(lang: ?[]const u8) ?[]const u8 {
    const name = lang orelse return null;
    if (std.mem.eql(u8, name, "Rust") or std.mem.eql(u8, name, "Zig") or
        std.mem.eql(u8, name, "C") or std.mem.eql(u8, name, "C++") or
        std.mem.eql(u8, name, "Java") or std.mem.eql(u8, name, "JavaScript") or
        std.mem.eql(u8, name, "TypeScript") or std.mem.eql(u8, name, "Go") or
        std.mem.eql(u8, name, "Swift") or std.mem.eql(u8, name, "Kotlin")) return "// ";
    if (std.mem.eql(u8, name, "Python") or std.mem.eql(u8, name, "Ruby") or
        std.mem.eql(u8, name, "Shell Script")) return "# ";
    if (std.mem.eql(u8, name, "Lua")) return "-- ";
    return null;
}
