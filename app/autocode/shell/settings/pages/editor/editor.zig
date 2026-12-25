//! Editor settings page, generated from the reference field table. Language-scoped rows
//! edit the selected language's overrides; "All languages" edits the global defaults.
const Grid = @import("../../controls/grid.zig").Grid;
const ui = @import("zigui_ui");
const Locale = @import("autocode_i18n").Locale;
const E = @import("autocode_settings_contract").editor;
const nav = @import("../../navigation/tree.zig");
const Page = @import("../../settings_page.zig").Page;
const rows = @import("../../controls/rows.zig");
const tr = @import("autocode_i18n").localized;

pub fn draw(page: *Page, c: *ui.Context, locale: Locale, pane: ui.Div, entry: nav.Entry, width: f32) ui.Id {
    const theme = c.theme;
    defer c.theme = theme;
    const layout = rows.setup(c, pane, width);
    const header = rows.header(c, locale, tr(locale, "Reload settings from JSON", "从 JSON 重新加载设置"));
    if (header.edit) page.requested = .edit_appearance_json;
    if (header.reload) page.requested = .reload_appearance_json;
    const body = rows.body(c, locale, entry, tr(locale, "Editor preferences", "编辑器设置内容"));
    defer body.end();
    if (page.editor_save_failed) rows.detail(c, tr(locale, "Could not save or reload settings.", "无法保存或重新加载设置。"));
    const g: Grid = .{ .p = page, .c = c, .l = locale, .width = layout.width, .stacked = layout.stacked };
    const first = g.languagePicker();
    for (E.groups, 0..) |group, index| {
        if (entry.topic_index) |topic| if (topic != index) continue;
        if (entry.topic_index == null) {
            ui.div(c).h(if (index == 0) 0 else 21).shrink(0).end();
            const box = ui.div(c).wFull().h(27).py(2).shrink(0);
            rows.detail(c, if (locale == .en) group.en else group.zh);
            box.end();
        }
        for (E.fields, 0..) |f, i| {
            if (f.group != index) continue;
            const id: E.Id = @fromBackingInt(@intCast(i));
            if (f.when) |when| if (page.editor_settings.get(when.id, g.language()).?.choice != when.choice) continue;
            g.row(id);
        }
    }
    return first;
}
