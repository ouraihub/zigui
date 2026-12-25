//! Panels settings, including the Terminal page's shared dock control.
const ui = @import("zigui_ui");
const Locale = @import("autocode_i18n").Locale;
const E = @import("autocode_settings_contract").editor;
const Page = @import("../../settings_page.zig").Page;
const nav = @import("../../navigation/tree.zig");
const rows = @import("../../controls/rows.zig");
const tr = @import("autocode_i18n").localized;
const Grid = @import("../../controls/grid.zig").Grid;

pub fn draw(page: *Page, c: *ui.Context, locale: Locale, pane: ui.Div, entry: nav.Entry, width: f32) ui.Id {
    const theme = c.theme;
    defer c.theme = theme;
    const layout = rows.setup(c, pane, width);
    const header = rows.header(c, locale, tr(locale, "Reload settings from JSON", "从 JSON 重新加载设置"));
    if (header.edit) page.requested = .edit_appearance_json;
    if (header.reload) page.requested = .reload_appearance_json;
    const body = rows.body(c, locale, entry, tr(locale, "Panel preferences", "面板设置内容"));
    defer body.end();
    if (page.editor_save_failed or page.terminal_save_failed)
        rows.detail(c, tr(locale, "Could not save or reload settings.", "无法保存或重新加载设置。"));
    const grid: Grid = .{ .p = page, .c = c, .l = locale, .width = layout.width, .stacked = layout.stacked };
    for (E.panels.groups, 0..) |group, index| {
        if (entry.topic_index) |selected| if (selected != index) continue;
        if (entry.topic_index == null)
            _ = rows.group(c, locale, .panels, .panels, .panels, .{ .en = group.en, .zh = group.zh }, index != 0);
        if (index == @backingInt(E.panels.Group.terminal))
            @import("terminal.zig").drawDock(
                page,
                c,
                locale,
                layout.stacked,
                layout.width,
                .{ .en = "Terminal Dock", .zh = "终端停靠位置" },
            );
        for (&E.panels.fields, 0..) |*f, i| {
            if (E.panels.groupIndex(f) != index) continue;
            if (f.when) |when| if (page.editor_settings.get(when.id, null).?.choice != when.choice) continue;
            grid.row(@fromBackingInt(@intCast(@as(usize, @backingInt(E.Id.project_panel_dock)) + i)));
        }
    }
    return header.id;
}
