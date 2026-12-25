//! Debugger settings page.
const ui = @import("zigui_ui");
const Locale = @import("autocode_i18n").Locale;
const E = @import("autocode_settings_contract").editor;
const Page = @import("../settings_page.zig").Page;
const nav = @import("../navigation/tree.zig");
const rows = @import("../controls/rows.zig");
const tr = @import("autocode_i18n").localized;
const Grid = @import("../controls/grid.zig").Grid;

pub fn draw(page: *Page, c: *ui.Context, locale: Locale, pane: ui.Div, entry: nav.Entry, width: f32) ui.Id {
    const theme = c.theme;
    defer c.theme = theme;
    const layout = rows.setup(c, pane, width);
    const header = rows.header(c, locale, tr(locale, "Reload settings from JSON", "从 JSON 重新加载设置"));
    if (header.edit) page.requested = .edit_appearance_json;
    if (header.reload) page.requested = .reload_appearance_json;
    const body = rows.body(c, locale, entry, tr(locale, "Debugger preferences", "调试器设置内容"));
    defer body.end();
    if (page.editor_save_failed)
        rows.detail(c, tr(locale, "Could not save or reload settings.", "无法保存或重新加载设置。"));
    if (entry.topic_index == null)
        _ = rows.group(c, locale, .debugger, .debugger, .debugger, .{ .en = "General", .zh = "常规" }, false);
    const grid: Grid = .{ .p = page, .c = c, .l = locale, .width = layout.width, .stacked = layout.stacked };
    inline for (E.debugger.ids) |name| grid.row(@field(E.Id, name));
    return header.id;
}
