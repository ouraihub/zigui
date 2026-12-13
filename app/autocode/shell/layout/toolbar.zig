//! Editor toolbar: path context, shell actions, and text selection controls.
const ui = @import("zigui_ui");
const Locale = @import("autocode_i18n").Locale;
const settings = @import("autocode_settings_contract");
const menu = @import("../menus/menu_catalog.zig");

pub const SelectionCommand = enum { all, line, clear };
pub const State = struct {
    selections_open: bool = false,
    controls_open: bool = false,
    line_numbers: ?bool = null,
};
pub const Result = struct {
    command: ?menu.Command = null,
    selection: ?SelectionCommand = null,
};

pub const height: f32 = 32;

pub fn draw(
    state: *State,
    c: *ui.Context,
    lang: Locale,
    path: []const u8,
    prefs: *const settings.editor.Settings,
    editing: bool,
    read_only: bool,
    can_reveal: bool,
    can_navigate: bool,
) Result {
    const m = c.theme.controls;
    c.key("editor-toolbar");
    const row = ui.div(c).row().wFull().h(height).px(m.gap).gap(m.gap).itemsCenter().clip();
    defer row.end();
    var result: Result = .{};
    if (prefs.flag(.toolbar_breadcrumbs, null)) {
        const path_box = ui.div(c).w(0).grow(1).clip();
        ui.text(c, path, .{ .mono = true, .truncate = true, .color = c.theme.muted });
        path_box.end();
    } else ui.spacer(c);
    const quick = prefs.flag(.toolbar_quick_actions, null);
    if (quick and ui.iconButton(c, "toolbar-find", label(lang, "查找", "Find in document"), .search, .{ .size = 24, .disabled = !can_navigate }).clicked)
        result.command = .find_document;
    if (editing and !read_only and prefs.flag(.toolbar_selections_menu, null)) {
        const trigger = ui.iconButton(c, "toolbar-selections", label(lang, "选区操作", "Selection Controls"), .ibeam, .{ .size = 24 });
        if (trigger.clicked) state.selections_open = !state.selections_open;
        if (ui.menuAboveEnd(c, "toolbar-selections-menu", &state.selections_open, trigger.id, .{ .w = 190, .h = 3 * 28 + 4 * m.gap })) |popup| {
            defer popup.end();
            const entries = [_]struct { command: SelectionCommand, zh: []const u8, en: []const u8 }{
                .{ .command = .all, .zh = "全选", .en = "Select All" },
                .{ .command = .line, .zh = "选择当前行", .en = "Select Line" },
                .{ .command = .clear, .zh = "清除选区", .en = "Clear Selection" },
            };
            for (entries) |entry| {
                if (item(c, @tagName(entry.command), label(lang, entry.zh, entry.en), false)) {
                    result.selection = entry.command;
                    popup.dismiss();
                }
            }
        }
    }
    if (quick) {
        const trigger = ui.iconButton(c, "toolbar-controls", label(lang, "编辑器控制", "Editor Controls"), .filter, .{ .size = 24 });
        if (trigger.clicked) state.controls_open = !state.controls_open;
        if (ui.menuAboveEnd(c, "editor-controls-menu", &state.controls_open, trigger.id, .{ .w = 220, .h = 4 * 28 + 5 * m.gap })) |popup| {
            defer popup.end();
            const numbers = state.line_numbers orelse prefs.flag(.gutter_line_numbers, null);
            if (item(c, "line-numbers", if (numbers) label(lang, "隐藏行号", "Hide Line Numbers") else label(lang, "显示行号", "Show Line Numbers"), !can_navigate)) {
                state.line_numbers = !numbers;
                popup.dismiss();
            }
            if (item(c, "go-to-line", label(lang, "转到行", "Go to line"), !can_navigate)) result.command = .go_to_line;
            if (item(c, "reveal", label(lang, "在项目中定位", "Reveal in project"), !can_reveal)) result.command = .reveal_file;
            if (item(c, "copy-path", label(lang, "复制相对路径", "Copy relative path"), false)) result.command = .copy_relative_path;
            if (result.command != null) popup.dismiss();
        }
    }
    return result;
}

fn item(c: *ui.Context, key: []const u8, text: []const u8, disabled: bool) bool {
    return ui.button(c, text, .{ .key = key, .variant = .ghost, .height = 28, .disabled = disabled, .truncate = true }).clicked;
}

fn label(lang: Locale, zh: []const u8, en: []const u8) []const u8 {
    return if (lang == .zh_cn) zh else en;
}
