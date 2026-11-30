const std = @import("std");
const ui = @import("zigui_ui");
const settings = @import("autocode_settings_contract");
const E = settings.editor;
const Options = ui.TextFieldOptions;

pub fn project(arena: std.mem.Allocator, opts: *Options, prefs: ?settings.EditorAppearance, editor: *const E.Settings, lang: ?[]const u8) void {
    const comment = if (editor.flag(.extend_comment_on_newline, lang)) lineCommentPrefix(lang) else null;
    opts.indent = .{
        .tab_size = @intFromFloat(editor.number(.tab_size, lang)),
        .hard_tabs = editor.flag(.hard_tabs, lang),
        .auto_indent = @fromBackingInt(@intCast(@backingInt(editor.choice(E.AutoIndent, .auto_indent, lang)))),
        .on_paste = editor.flag(.auto_indent_on_paste, lang),
        .line_comment_prefix = comment,
    };
    opts.auto_close_brackets = editor.flag(.use_autoclose, lang);
    opts.auto_surround = editor.flag(.use_auto_surround, lang);
    opts.always_treat_brackets_as_autoclosed = editor.flag(.always_treat_brackets_as_autoclosed, lang);
    opts.middle_click_paste = editor.flag(.middle_click_paste, lang);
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
