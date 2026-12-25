//! Agent Chat preferences and links to engine and model configuration.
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
    const body = rows.body(c, locale, entry, tr(locale, "Agent Chat preferences", "智能体对话设置内容"));
    defer body.end();
    if (page.editor_save_failed) rows.detail(c, tr(locale, "Could not save or reload settings.", "无法保存或重新加载设置。"));
    const grid: Grid = .{ .p = page, .c = c, .l = locale, .width = layout.width, .stacked = layout.stacked };
    for (E.agent_chat.groups, 0..) |group, index| {
        if (entry.topic_index) |selected| if (selected != index) continue;
        if (entry.topic_index == null) {
            if (index != 0) ui.div(c).h(21).shrink(0).end();
            const heading = ui.div(c).wFull().h(27).py(2).shrink(0);
            rows.detail(c, tr(locale, group.en, group.zh));
            heading.end();
        }
        for (field_ids) |id| {
            if (E.agent_chat.groupIndex(E.field(id)).? == index) grid.row(id);
        }
    }
    if (entry.topic_index == null or entry.topic_index == @backingInt(E.agent_chat.Group.new_chats)) shortcuts(page, c, locale);
    return header.id;
}

fn shortcuts(page: *Page, c: *ui.Context, locale: Locale) void {
    const actions = ui.div(c).wFull().itemsStart().gap(c.theme.controls.gap).shrink(0);
    defer actions.end();
    if (ui.button(c, tr(locale, "Open Coding Partners", "打开编码搭档"), .{ .key = "open-partners", .truncate = true }).clicked)
        page.show(.partners);
    if (page.services != null) {
        if (ui.button(c, tr(locale, "Open Model Services", "打开模型服务"), .{ .key = "open-services", .truncate = true }).clicked)
            page.show(.services);
    } else rows.detail(c, tr(locale, "Model services are unavailable in this session.", "此会话无法使用模型服务。"));
}

const field_ids = blk: {
    var ids: [E.agent_chat.ids.len]E.Id = undefined;
    for (E.agent_chat.ids, &ids) |name, *id| id.* = @field(E.Id, name);
    break :blk ids;
};
