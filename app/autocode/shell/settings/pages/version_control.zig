//! Version Control settings page.
const ui = @import("zigui_ui");
const Locale = @import("autocode_i18n").Locale;
const E = @import("autocode_settings_contract").editor;
const nav = @import("../navigation/tree.zig");
const Page = @import("../settings_page.zig").Page;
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
    const body = rows.body(c, locale, entry, tr(locale, "Version Control preferences", "版本控制设置内容"));
    defer body.end();
    if (page.editor_save_failed) rows.detail(c, tr(locale, "Could not save or reload settings.", "无法保存或重新加载设置。"));
    const group = entry.topic_index;
    const grid: Grid = .{ .p = page, .c = c, .l = locale, .width = layout.width, .stacked = layout.stacked };
    const disabled = page.editor_settings.flag(.git_disable_git, null);
    const blame = page.editor_settings.flag(.git_inline_blame_enabled, null);
    for (E.version_control.groups, 0..) |title, index| {
        if (group) |selected| if (selected != index) continue;
        if (group == null) {
            if (index != 0) ui.div(c).h(21).shrink(0).end();
            const box = ui.div(c).wFull().h(27).py(2).shrink(0);
            rows.detail(c, if (locale == .en) title.en else title.zh);
            box.end();
        }
        for (field_ids) |id| {
            if (E.version_control.groupIndex(E.field(id)) != index) continue;
            const integration_child = id == .git_enable_status or id == .git_enable_diff or id == .git_remote_avatars;
            const blame_child = id == .git_inline_blame_location;
            if ((integration_child and disabled) or (blame_child and !blame)) continue;
            var field = grid;
            field.nested = integration_child or blame_child;
            field.row(id);
        }
    }
    return header.id;
}

const field_ids = blk: {
    var ids: [E.version_control.ids.len]E.Id = undefined;
    for (E.version_control.ids, &ids) |name, *id| id.* = @field(E.Id, name);
    break :blk ids;
};
