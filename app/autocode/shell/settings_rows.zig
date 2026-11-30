//! Shared settings page layout matching the Rust SettingsWindow.
const ui = @import("zigui_ui");
const Locale = @import("autocode_i18n").Locale;
const nav = @import("settings_nav.zig");
const tr = @import("settings_content.zig").localized;

pub const control_height = 28;

pub fn setup(c: *ui.Context, page: ui.Div, page_width: f32) struct { stacked: bool, width: f32 } {
    c.theme.font_size *= 0.875;
    c.theme.radius = 4;
    c.theme.controls.icon_size = 14;
    c.theme.controls.button_pad_x = 8;
    c.theme.controls.toggle_height = 20;
    const gutter = @min(32, @max(0, page_width / 12));
    _ = page.px(gutter).gap(24);
    c.node(page.index).style.padding.top = 24;
    const available = @max(0, page_width - 2 * gutter);
    const stacked = available < 26 * c.theme.font_size;
    return .{ .stacked = stacked, .width = @min(240, if (stacked) available else available / 2) };
}

pub fn header(c: *ui.Context, locale: Locale, reload_name: []const u8) struct { id: ui.Id, edit: bool, reload: bool } {
    const bar = ui.div(c).row().wFull().h(22).shrink(0).itemsCenter().gap(8);
    defer bar.end();
    const badge = ui.div(c).row().hFull().px(4).center().rounded(c.theme.radius).bg(c.theme.surface_pressed);
    ui.text(c, tr(locale, "User", "用户"), .{ .color = c.theme.accent });
    badge.end();
    const product = ui.div(c).grow(1).shrink(1).clip();
    ui.text(c, "autocode", .{ .truncate = true });
    product.end();
    const refresh = ui.iconButton(c, "reload-json", reload_name, .refresh, .{ .size = 22 });
    ui.tooltip(c, refresh.id, reload_name);
    const action = ui.div(c).row();
    defer action.end();
    const edit = ui.button(c, tr(locale, "Edit in settings.json", "在 settings.json 中编辑"), .{
        .key = "edit-json",
        .height = 22,
        .truncate = true,
    });
    return .{ .id = c.node(c.node(action.index).first_child).id, .edit = edit.clicked, .reload = refresh.clicked };
}

pub fn body(c: *ui.Context, locale: Locale, entry: nav.Entry, accessible_name: []const u8) ui.Div {
    const viewport = ui.div(c).wFull().h(0).grow(1).scrollY();
    c.node(viewport.index).name = accessible_name;
    c.node(viewport.index).semantic = .group;
    const title = ui.div(c).wFull().minH(24).justifyCenter().shrink(0);
    ui.text(c, entry.label(locale), .{ .size = c.theme.font_size * (8.0 / 7.0), .wrap = true });
    title.end();
    ui.div(c).h(12).shrink(0).end();
    return viewport;
}

pub fn group(c: *ui.Context, locale: Locale, content: nav.Content, overview: nav.Content, section: nav.Content, title: nav.Title, spaced: bool) bool {
    if (content != overview) return content == section;
    if (spaced) ui.div(c).h(21).shrink(0).end();
    const box = ui.div(c).wFull().h(27).py(2).shrink(0);
    detail(c, title.text(locale));
    box.end();
    return true;
}

pub fn select(c: *ui.Context, key: []const u8, title: []const u8, choices: []const []const u8, selected: ?usize, placeholder: []const u8, width: f32) ui.SelectResponse {
    return ui.select(c, title, choices, selected, .{
        .key = key,
        .width = valueWidth(c, if (selected) |index| choices[index] else placeholder, width),
        .menu_width = width,
        .placeholder = placeholder,
        .compact = true,
        .height = control_height,
    });
}

pub fn valueWidth(c: *ui.Context, value: []const u8, max_width: f32) f32 {
    const m = c.theme.controls;
    return @min(max_width, @ceil(c.text.width(value, .{ .size = c.theme.font_size })) + m.icon_size + m.inset + 16);
}

pub fn row(c: *ui.Context, stacked: bool) ui.Div {
    ui.divider(c);
    const box = ui.div(c).wFull().minH(74).py(12).gap(c.theme.controls.gap).shrink(0);
    return if (stacked) box.itemsEnd() else box.row().itemsCenter();
}

pub fn label(c: *ui.Context, stacked: bool) ui.Div {
    const box = ui.div(c).gap(2);
    return if (stacked) box.wFull() else box.grow(1).shrink(1);
}

pub fn name(c: *ui.Context, value: []const u8) void {
    ui.text(c, value, .{ .truncate = true });
}

pub fn detail(c: *ui.Context, value: []const u8) void {
    ui.text(c, value, .{ .wrap = true, .color = c.theme.muted, .size = c.theme.font_size * (6.0 / 7.0) });
}

pub fn jsonRow(c: *ui.Context, locale: Locale, stacked: bool, title: []const u8, description: []const u8, value: ?[]const u8, key: []const u8, accessible_name: []const u8) bool {
    const box = row(c, stacked);
    defer box.end();
    const text = label(c, stacked);
    name(c, title);
    detail(c, description);
    if (value) |extra| detail(c, extra);
    text.end();
    const action = ui.div(c).row().shrink(0);
    defer action.end();
    return ui.button(c, tr(locale, "Edit in settings.json", "在 settings.json 中编辑"), .{
        .key = key,
        .accessible_name = accessible_name,
        .height = control_height,
        .pad_x = 12,
        .truncate = true,
    }).clicked;
}
