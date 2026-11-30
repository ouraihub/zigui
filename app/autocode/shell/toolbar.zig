//! Editor toolbar: path context, shell actions, and text selection controls.
const std = @import("std");
const ui = @import("zigui_ui");
const Locale = @import("autocode_i18n").Locale;
const settings = @import("autocode_settings_contract");
const menu = @import("menu_catalog.zig");

pub const SelectionCommand = enum { all, line, clear };
pub const State = struct { selections_open: bool = false };
pub const Result = struct {
    command: ?menu.Command = null,
    selection: ?SelectionCommand = null,
};

pub fn draw(
    state: *State,
    c: *ui.Context,
    lang: Locale,
    path: []const u8,
    prefs: *const settings.editor.Settings,
    editing: bool,
    read_only: bool,
    can_reveal: bool,
    can_copy: bool,
    can_navigate: bool,
) Result {
    const m = c.theme.controls;
    c.key("editor-toolbar");
    const row = ui.div(c).row().wFull().h(1.5 * c.theme.font_size + 2 * m.button_pad_y)
        .gap(m.inset).itemsCenter().clip();
    defer row.end();
    var result: Result = .{};
    if (prefs.flag(.toolbar_breadcrumbs, null)) breadcrumbs(c, path);
    if (prefs.flag(.toolbar_quick_actions, null)) {
        ui.spacer(c);
        if (quick(c, lang, "toolbar-find", .find_document, .search, !can_navigate)) result.command = .find_document;
        if (quick(c, lang, "toolbar-line", .go_to_line, .key, !can_navigate)) result.command = .go_to_line;
        if (quick(c, lang, "toolbar-reveal", .reveal_file, .file, !can_reveal)) result.command = .reveal_file;
        if (quick(c, lang, "toolbar-copy", .copy_relative_path, .copy, !can_copy)) result.command = .copy_relative_path;
    }
    if (editing and !read_only and prefs.flag(.toolbar_selections_menu, null)) {
        const label = if (lang == .zh_cn) "选区" else "Selection";
        c.key("toolbar-selections-anchor");
        const anchor = ui.div(c).itemsCenter();
        const trigger = ui.button(c, label, .{ .key = "toolbar-selections", .height = 26, .truncate = true });
        anchor.end();
        if (trigger.clicked) state.selections_open = true;
        const popup = ui.menu(c, "toolbar-selections-menu", &state.selections_open, anchor.id(), .{ .w = 190, .h = 3 * 30 + 2 * m.gap }) orelse return result;
        defer popup.end();
        const entries = [_]struct { command: SelectionCommand, zh: []const u8, en: []const u8 }{
            .{ .command = .all, .zh = "全选", .en = "Select All" },
            .{ .command = .line, .zh = "选择当前行", .en = "Select Line" },
            .{ .command = .clear, .zh = "清除选区", .en = "Clear Selection" },
        };
        for (entries) |entry| {
            c.key(@tagName(entry.command));
            if (ui.button(c, if (lang == .zh_cn) entry.zh else entry.en, .{ .variant = .ghost, .truncate = true }).clicked) {
                result.selection = entry.command;
                popup.dismiss();
            }
        }
    }
    return result;
}

fn breadcrumbs(c: *ui.Context, path: []const u8) void {
    var parts = std.mem.splitAny(u8, path, "/\\");
    var first = true;
    while (parts.next()) |part| {
        if (part.len == 0) continue;
        if (!first) ui.text(c, "›", .{ .color = c.theme.muted });
        first = false;
        ui.text(c, part, .{ .truncate = true, .color = c.theme.muted });
    }
}

fn quick(c: *ui.Context, lang: Locale, key: []const u8, command: menu.Command, glyph: ui.Icon, disabled: bool) bool {
    const label = switch (command) {
        .find_document => if (lang == .zh_cn) "查找" else "Find in document",
        .go_to_line => if (lang == .zh_cn) "转到行" else "Go to line",
        .reveal_file => if (lang == .zh_cn) "在项目中定位" else "Reveal in project",
        .copy_relative_path => if (lang == .zh_cn) "复制相对路径" else "Copy relative path",
        else => unreachable,
    };
    return ui.iconButton(c, key, label, glyph, .{ .size = 24, .disabled = disabled }).clicked;
}
