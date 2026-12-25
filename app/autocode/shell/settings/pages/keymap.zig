//! Two-column Keymap preferences; the workbench owns the editor and persistence.
const ui = @import("zigui_ui");
const Locale = @import("autocode_i18n").Locale;
const BaseKeymap = @import("autocode_settings_contract").BaseKeymap;
const nav = @import("../navigation/tree.zig");
const Page = @import("../settings_page.zig").Page;
const rows = @import("../controls/rows.zig");
const tr = @import("autocode_i18n").localized;

pub fn draw(self: *Page, c: *ui.Context, locale: Locale, pane: ui.Div, entry: nav.Entry, width: f32) ui.Id {
    const theme = c.theme;
    defer c.theme = theme;
    const grid = rows.setup(c, pane, width);
    c.node(pane.index).style.padding.left = @min(28, width / 12);
    c.node(pane.index).style.gap = 22;
    const head = rows.header(c, locale, tr(locale, "Reload settings and keybindings", "重新加载设置和快捷键"));
    if (head.edit) self.requested = .edit_keymap_settings;
    if (head.reload) self.requested = .reload_keymap_settings;
    const body = rows.body(c, locale, entry, tr(locale, "Keymap preferences", "键位映射内容"));
    _ = body.gap(0);
    defer body.end();
    if (self.keymap_save_failed) rows.detail(c, tr(
        locale,
        "Could not save or reload the keymap. The active shortcuts were not changed.",
        "无法保存或重新加载键位映射；当前快捷键未更改。",
    ));
    const content = entry.content();
    var first = head.id;
    if (rows.group(c, locale, content, .keymap, .keybindings, .{ .en = "Keybindings", .zh = "快捷键" }, false)) {
        const row = rows.row(c, grid.stacked);
        defer row.end();
        const label = rows.label(c, grid.stacked);
        rows.name(c, tr(locale, "Edit Keybindings", "编辑快捷键"));
        rows.detail(c, tr(locale, "Customize keybindings in the keymap editor.", "在键位映射编辑器中自定义快捷键。"));
        label.end();
        const action = ui.div(c).row().shrink(0);
        defer action.end();
        const open = ui.button(c, tr(locale, "Open Keymap ↗", "打开键位映射 ↗"), .{
            .key = "open-keymap",
            .accessible_name = tr(locale, "Open Keymap", "打开键位映射"),
            .height = rows.control_height,
            .truncate = true,
        });
        first = c.node(c.node(action.index).first_child).id;
        if (open.clicked) self.requested = .open_keymap;
    }
    if (rows.group(c, locale, content, .keymap, .base_keymap, .{ .en = "Base Keymap", .zh = "基础键位映射" }, true)) {
        const row = rows.row(c, grid.stacked);
        defer row.end();
        const title = tr(locale, "Base Keymap", "基础键位映射");
        const label = rows.label(c, grid.stacked);
        rows.name(c, title);
        rows.detail(c, tr(locale, "The name of a base set of key bindings to use.", "要使用的基础快捷键方案名称。"));
        label.end();
        const select = rows.select(c, "base-keymap", title, &BaseKeymap.names, @backingInt(self.base_keymap), "", grid.width);
        if (content == .base_keymap) first = select.id;
        if (select.picked) |index| {
            const preset: BaseKeymap = @fromBackingInt(@intCast(index));
            if (preset != self.base_keymap) self.requested = .{ .base_keymap = preset };
        }
    }
    return first;
}
