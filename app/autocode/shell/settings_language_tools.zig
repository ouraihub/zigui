//! Languages & Tools overview, topic pages, and per-language overrides.
const std = @import("std");
const ui = @import("zigui_ui");
const Locale = @import("autocode_i18n").Locale;
const E = @import("autocode_settings_contract").editor;
const Page = @import("settings_page.zig").Page;
const nav = @import("settings_nav.zig");
const rows = @import("settings_rows.zig");
const tr = @import("settings_content.zig").localized;
const Grid = @import("settings_editor.zig").Grid;
const Group = E.language_tools.Group;

pub fn draw(page: *Page, c: *ui.Context, locale: Locale, pane: ui.Div, entry: nav.Entry, width: f32) ui.Id {
    const theme = c.theme;
    defer c.theme = theme;
    const layout = rows.setup(c, pane, width);
    const header = rows.header(c, locale, tr(locale, "Reload settings from JSON", "从 JSON 重新加载设置"));
    if (header.edit) page.requested = .edit_appearance_json;
    if (header.reload) page.requested = .reload_appearance_json;
    const body = rows.body(c, locale, entry, tr(locale, "Language and tool preferences", "语言和工具设置内容"));
    defer body.end();
    if (page.editor_save_failed) rows.detail(c, tr(locale, "Could not save or reload settings.", "无法保存或重新加载设置。"));
    const g: Grid = .{ .p = page, .c = c, .l = locale, .width = layout.width, .stacked = layout.stacked };
    const topic: ?Group = if (entry.topic_index) |index| @fromBackingInt(@intCast(index)) else null;
    const focus = if (topic == null or topic == .lsp or topic == .completions or topic == .debuggers or topic == .prettier)
        g.languagePicker()
    else
        header.id;
    for (E.language_tools.groups, 0..) |group, index| {
        if (entry.topic_index) |selected| if (selected != index) continue;
        if (topic == null) {
            if (index != 0) ui.div(c).h(21).shrink(0).end();
            const box = ui.div(c).wFull().h(27).py(2).shrink(0);
            rows.detail(c, tr(locale, group.en, group.zh));
            box.end();
        }
        if (index == @backingInt(Group.languages)) {
            drawLanguages(g);
        } else {
            for (E.fields, 0..) |_, i| {
                const id: E.Id = @fromBackingInt(@intCast(i));
                if (E.language_tools.inGroup(id, index)) g.row(id);
            }
        }
    }
    return focus;
}

fn drawLanguages(g: Grid) void {
    const label = tr(g.l, "Configure", "配置");
    if (g.p.editor_languages.len == 0) {
        rows.detail(g.c, tr(g.l, "No registered languages or language overrides.", "没有已注册的语言或语言覆盖设置。"));
        return;
    }
    for (g.p.editor_languages, 0..) |name, i| {
        g.c.keyInt(i);
        ui.divider(g.c);
        const item = ui.div(g.c).wFull().row().itemsCenter().gap(8).minH(48).shrink(0);
        defer item.end();
        const left = ui.div(g.c).grow(1).shrink(1).clip();
        rows.name(g.c, name);
        if (i < g.p.editor_language_servers.len) {
            rows.detail(g.c, g.p.editor_language_servers[i] orelse tr(g.l, "No language server selected", "未选用语言服务器"));
        }
        left.end();
        const accessible = std.fmt.allocPrint(g.c.alloc(), "{s}: {s}", .{ label, name }) catch @panic("language settings: out of memory");
        const action = ui.div(g.c).row().shrink(0);
        defer action.end();
        if (ui.button(g.c, label, .{ .key = "configure", .accessible_name = accessible, .height = rows.control_height }).clicked) {
            g.p.configureLanguage(name);
        }
    }
}
