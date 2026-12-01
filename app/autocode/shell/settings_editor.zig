//! Editor settings page, generated from the reference field table. Language-scoped rows
//! edit the selected language's overrides; "All languages" edits the global defaults.
const std = @import("std");
const ui = @import("zigui_ui");
const Locale = @import("autocode_i18n").Locale;
const E = @import("autocode_settings_contract").editor;
const nav = @import("settings_nav.zig");
const Page = @import("settings_page.zig").Page;
const rows = @import("settings_rows.zig");
const stepper = @import("settings_terminal.zig").terminalStepper;
const tr = @import("settings_content.zig").localized;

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

pub const Grid = struct {
    p: *Page,
    c: *ui.Context,
    l: Locale,
    width: f32,
    stacked: bool,

    fn language(g: Grid) ?[]const u8 {
        return g.p.editor_language;
    }

    fn text(g: Grid, title: E.Title) []const u8 {
        return if (g.l == .en) title.en else title.zh;
    }

    pub fn languagePicker(g: Grid) ui.Id {
        const box = rows.row(g.c, g.stacked);
        defer box.end();
        const label = rows.label(g.c, g.stacked);
        rows.name(g.c, tr(g.l, "Language", "语言"));
        rows.detail(g.c, tr(g.l, "Language-specific rows edit this language's overrides. All Languages edits the defaults.", "按语言的设置项会修改该语言的覆盖值。「所有语言」修改默认值。"));
        label.end();
        const names = g.p.editor_languages;
        const choices = g.c.alloc().alloc([]const u8, names.len + 1) catch @panic("editor settings: out of memory");
        choices[0] = tr(g.l, "All Languages", "所有语言");
        @memcpy(choices[1..], names);
        var current: usize = 0;
        if (g.language()) |name| for (names, 1..) |item, i| if (std.mem.eql(u8, item, name)) {
            current = i;
        };
        const pick = rows.select(g.c, "editor-language", tr(g.l, "Language", "语言"), choices, current, "", g.width);
        if (pick.picked) |i| g.p.editor_language = if (i == 0) null else names[i - 1];
        return pick.id;
    }

    pub fn row(g: Grid, id: E.Id) void {
        const f = E.field(id);
        const available = E.available.contains(id);
        const box = rows.row(g.c, g.stacked);
        defer box.end();
        const label = rows.label(g.c, g.stacked);
        rows.name(g.c, g.text(f.title));
        rows.detail(g.c, g.text(f.detail));
        if (id == .language_servers and g.language() != null) {
            for (g.p.editor_languages, 0..) |name, i| {
                if (i >= g.p.editor_language_servers.len or !std.mem.eql(u8, name, g.language().?)) continue;
                rows.detail(g.c, if (g.p.editor_language_servers[i]) |selected|
                    g.c.alloc().print("{s}{s}", .{ tr(g.l, "Selected server: ", "选用的服务器："), selected }) catch @panic("editor settings: out of memory")
                else
                    tr(g.l, "No language server selected", "未选用语言服务器"));
                break;
            }
        }
        if (!available and (f.kind != .json or id == .debuggers or f.group >= E.groups.len))
            rows.detail(g.c, tr(g.l, "Not yet supported in this build; settings only.", "当前版本尚不支持，仅保留设置值。"));
        label.end();
        const scope = if (f.scope == .language) g.language() else null;
        const overridden = scope != null and g.p.editor_settings.explicit(id, scope) != null;
        const controls = ui.div(g.c).row().itemsCenter().gap(6).shrink(0);
        defer controls.end();
        g.c.key(@tagName(id));
        if (overridden and g.reset(f)) return g.change(id, null);
        const value = g.p.editor_settings.get(id, scope);
        switch (f.kind) {
            .json => if (ui.button(g.c, tr(g.l, "Edit in settings.json", "在 settings.json 中编辑"), .{
                .key = "json",
                .accessible_name = std.fmt.allocPrint(g.c.alloc(), "{s}{s}", .{ tr(g.l, "Edit in settings.json: ", "在 settings.json 中编辑："), g.text(f.title) }) catch @panic("editor settings: out of memory"),
                .height = rows.control_height,
                .pad_x = 12,
                .truncate = true,
            }).clicked) {
                g.p.requested = .edit_appearance_json;
            },
            .toggle => {
                var on = value.?.flag;
                if (ui.toggleStyled(g.c, g.text(f.title), &on, .{ .key = "toggle", .show_label = false, .track_width = 32 }).clicked)
                    g.change(id, .{ .flag = on });
            },
            .choice => |choices| {
                const labels = g.c.alloc().alloc([]const u8, choices.len) catch @panic("editor settings: out of memory");
                for (choices, labels) |choice, *item| item.* = g.text(choice.title);
                const current: ?usize = if (value) |v| v.choice else null;
                if (rows.select(g.c, "choice", g.text(f.title), labels, current, tr(g.l, "Inherit", "继承"), g.width).picked) |i|
                    g.change(id, .{ .choice = @intCast(i) });
            },
            .number => |n| {
                const fmt_value = value.?.number;
                const next = if (n.integer)
                    stepper(g.p, g.c, g.l, @tagName(id), g.text(f.title), fmt_value, n.step, n.min, n.max, "{d:.0}")
                else
                    stepper(g.p, g.c, g.l, @tagName(id), g.text(f.title), fmt_value, n.step, n.min, n.max, "{d}");
                if (next) |number| g.change(id, .{ .number = number });
            },
        }
    }

    fn reset(g: Grid, f: *const E.Field) bool {
        const label = std.fmt.allocPrint(g.c.alloc(), "{s}{s}", .{ tr(g.l, "Reset ", "重置"), g.text(f.title) }) catch @panic("editor settings: out of memory");
        return ui.iconButton(g.c, "reset", label, .undo, .{ .size = 18 }).clicked;
    }

    fn change(g: Grid, id: E.Id, value: ?E.Value) void {
        g.p.requested = .{ .editor = .{ .id = id, .language = g.language(), .value = value } };
    }
};
