//! Editable preference controls and read-only keymap content for the settings page.
const ui = @import("zigui_ui");
const i18n = @import("autocode_i18n");
const std = @import("std");
const settings = @import("autocode_settings_contract");
const nav = @import("settings_nav.zig");

pub fn drawKeymap(bindings: []const settings.Binding, c: *ui.Context, locale: i18n.Locale, page: ui.Div, entry: nav.Entry) ui.Id {
    const header = pageHeader(c, locale, page, entry);
    if (bindings.len == 0) {
        ui.text(c, locale.text(.keymap_empty), .{ .wrap = true, .color = c.theme.muted });
        return header;
    }
    ui.text(c, locale.text(.keymap_read_only), .{ .wrap = true, .color = c.theme.muted });
    bindingRow(c, .{ locale.text(.keymap_keys), locale.text(.keymap_action), locale.text(.keymap_context) }, true);
    for (bindings) |binding| bindingRow(c, .{
        binding.keystrokes,
        binding.action.name,
        if (binding.context.len == 0) locale.text(.keymap_global) else binding.context,
    }, false);
    return header;
}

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

fn bindingRow(c: *ui.Context, cells: [3][]const u8, header: bool) void {
    const row = ui.div(c).row().wFull().gap(c.theme.controls.gap).shrink(0);
    defer row.end();
    for (cells, 0..) |cell, index| {
        const column = ui.div(c).w(0).grow(1);
        defer column.end();
        ui.text(c, cell, .{ .weight = if (header) .semibold else .regular, .mono = !header and index == 0, .wrap = true });
    }
}

pub fn heading(c: *ui.Context, label: []const u8) void {
    ui.text(c, label, .{ .weight = .semibold, .truncate = true });
}
