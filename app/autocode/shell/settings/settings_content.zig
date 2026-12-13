//! Shared labels and headings for settings views.
const ui = @import("zigui_ui");
const i18n = @import("autocode_i18n");
const nav = @import("settings_nav.zig");

pub fn localized(locale: i18n.Locale, en: []const u8, zh: []const u8) []const u8 {
    return (nav.Title{ .en = en, .zh = zh }).text(locale);
}

pub fn pageHeader(c: *ui.Context, locale: i18n.Locale, page: ui.Div, entry: nav.Entry) ui.Id {
    const m = c.theme.controls;
    _ = page.p(2 * m.gap).scrollY();
    const root: nav.Entry = .{ .section = entry.section };
    const top = ui.div(c).wFull().gap(m.inset).shrink(0).rounded(c.theme.radius);
    defer top.end();
    if (entry.topic_index != null) ui.text(c, root.label(locale), .{ .color = c.theme.muted, .truncate = true });
    const label = entry.label(locale);
    ui.text(c, label, .{ .weight = .semibold, .size = 1.25 * c.theme.font_size, .wrap = true });
    const node = c.node(top.index);
    node.name = label;
    node.semantic = .group;
    node.focusable = true;
    if (c.focus == top.id()) _ = top.border(c.theme.focus, m.focus_width);
    return top.id();
}

pub fn heading(c: *ui.Context, label: []const u8) void {
    ui.text(c, label, .{ .weight = .semibold, .truncate = true });
}
