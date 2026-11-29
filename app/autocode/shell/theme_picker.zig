//! Search and session selection for the borrowed Autocode theme catalog.
const std = @import("std");
const ui = @import("zigui_ui");
const i18n = @import("autocode_i18n");
const settings = @import("autocode_settings_contract");
const eql = std.mem.eql;

pub const Picker = struct {
    kind: enum { colors, icons } = .colors,
    open: bool = false,
    /// Borrowed from the active configuration snapshot.
    catalog: []const settings.ThemeInfo = &.{},
    /// Optional package ID, borrowed for the current invocation only.
    package_filter: ?[]const u8 = null,
    configured_name: []const u8 = settings.dark_theme_name,
    choice: settings.ThemeChoice = .configured,
    requested: ?settings.ThemeChoice = null,
    persist: bool = false,
    save_failed: bool = false,
    preview: ?[]const u8 = null,
    highlighted: ?[]const u8 = null,
    query: ?ui.EditBuffer = null,

    /// Releases the editable search buffer; theme names remain owned by the config.
    pub fn deinit(self: *Picker) void {
        if (self.query) |*query| query.deinit();
    }

    /// Returns the confirmed theme, excluding previews.
    pub fn confirmedName(self: *const Picker) []const u8 {
        return switch (self.choice) {
            .configured => self.configured_name,
            .named => |name| name,
        };
    }

    /// Projects the active preview only while the dialog is open.
    pub fn effectiveName(self: *const Picker) []const u8 {
        if (self.open) if (self.preview) |name| return name;
        return self.confirmedName();
    }

    /// Opens the filtered picker using the stable package ID from the catalog.
    pub fn openPackage(self: *Picker, id: []const u8) bool {
        for (self.catalog) |entry| {
            const package = entry.package_id orelse continue;
            if (!eql(u8, package, id)) continue;
            self.package_filter = package;
            self.open = true;
            return true;
        }
        return false;
    }

    /// Remaps a session override when replacing the catalog.
    pub fn rebindChoice(self: *Picker) void {
        if (self.choice != .named) return;
        if (self.kind == .icons and self.choice.named.len == 0) return;
        for (self.catalog) |entry| {
            if (!eql(u8, entry.name, self.choice.named)) continue;
            self.choice = .{ .named = entry.name };
            return;
        }
        self.choice = .configured;
    }

    /// Builds the picker and reports selection; no configuration is changed here.
    pub fn draw(self: *Picker, c: *ui.Context, locale: i18n.Locale) void {
        const m = c.theme.controls;
        const line = c.text.lineHeight(.{ .size = c.theme.font_size });
        const row_h = @max(line, m.icon_size) + 2 * m.button_pad_y;
        const chrome = 3 * line + row_h + 7 * m.gap;
        var available: usize = 0;
        for (self.catalog) |entry| {
            if (self.includes(entry)) available += 1;
        }
        const rows: f32 = @floatFromInt(@max(1, @min(10, available)));
        const key = if (self.kind == .icons) "icon-theme-picker" else "theme-picker";
        const dialog = ui.dialog(c, key, &self.open, .{
            .w = 544,
            .h = chrome + rows * row_h,
        }) orelse {
            if (self.query) |*query| query.deinit();
            self.package_filter = null;
            self.query = null;
            self.highlighted = null;
            self.preview = null;
            self.save_failed = false;
            return;
        };
        defer dialog.end();
        dialog.setName(locale.text(if (self.kind == .icons) .select_icon_theme else .select_theme));
        const first = self.query == null;
        if (first) {
            self.query = .init(c.gpa);
            self.highlighted = self.confirmedName();
        }
        const query = &self.query.?;
        const search = locale.text(if (self.kind == .icons) .icon_theme_search else .theme_search);
        const field = ui.textField(c, search, query, .{
            .key = "theme-search",
            .placeholder = search,
            .report_navigation = true,
        });
        if (c.focus == 0) c.setFocus(c.preferredFocusWithin(dialog.panel.id()) orelse 0);

        var matches: std.ArrayList(settings.ThemeInfo) = .empty;
        var current: ?usize = null;
        const needle = std.mem.trim(u8, query.text(), " \t");
        for (self.catalog) |entry| {
            if (!self.includes(entry) or !matchesQuery(entry.name, needle)) continue;
            if (self.highlighted) |name| {
                if (eql(u8, name, entry.name)) current = matches.items.len;
            }
            matches.append(c.alloc(), entry) catch @panic("theme picker: out of memory");
        }
        const count = matches.items.len;
        if (count != 0) {
            var index = current orelse 0;
            if (field.navigation) |direction| index = switch (direction) {
                .up => if (index == 0) count - 1 else index - 1,
                .down => if (index == count - 1) 0 else index + 1,
            };
            const name = matches.items[index].name;
            self.highlighted = name;
            if (field.submitted) {
                self.requested = .{ .named = name };
                if (!self.persist) {
                    dialog.dismiss();
                    return;
                }
            }
            if (field.changed or field.navigation != null) self.preview = name;
            const height = @min(rows * row_h, @max(0, c.size.h - chrome));
            const reveal = if (first or self.save_failed or field.changed or
                field.navigation != null) index else null;
            const list = ui.virtualListReveal(c, "theme-results", count, row_h, height, reveal);
            defer list.end();
            for (list.first..list.stop) |i| {
                const item = matches.items[i];
                const confirmed = eql(u8, item.name, self.confirmedName());
                if (themeRow(c, item, locale, row_h, i == index, confirmed)) {
                    self.requested = .{ .named = item.name };
                    self.highlighted = item.name;
                    if (!self.persist) dialog.dismiss();
                    return;
                }
            }
        } else {
            self.preview = null;
            ui.text(c, locale.text(.theme_no_matches), .{ .color = c.theme.muted, .wrap = true });
        }
        const note: i18n.Message = if (self.save_failed)
            .theme_save_failed
        else if (self.persist)
            .theme_saved_on_confirm
        else
            .theme_session_only;
        ui.text(c, locale.text(note), .{ .color = c.theme.muted, .wrap = true });
        if (ui.button(c, locale.text(.cancel), .{ .key = "cancel", .variant = .ghost }).clicked) {
            dialog.dismiss();
        }
    }

    fn includes(self: *const Picker, entry: settings.ThemeInfo) bool {
        const filter = self.package_filter orelse return true;
        return eql(u8, filter, entry.package_id orelse return false);
    }
};

fn matchesQuery(name: []const u8, needle: []const u8) bool {
    // Case-insensitive ASCII matching, retaining catalog order and exact non-ASCII bytes.
    var at: usize = 0;
    for (name) |ch| {
        if (at == needle.len) return true;
        if (std.ascii.toLower(ch) == std.ascii.toLower(needle[at])) at += 1;
    }
    return at == needle.len;
}

fn themeRow(
    c: *ui.Context,
    item: settings.ThemeInfo,
    locale: i18n.Locale,
    height: f32,
    active: bool,
    confirmed: bool,
) bool {
    const name = item.name;
    const th = c.theme;
    const m = th.controls;
    c.key(name);
    const row = ui.div(c).row().wFull().h(height).shrink(0).px(m.gap).gap(m.gap)
        .itemsCenter().rounded(th.radius).clip();
    defer row.end();
    const hit = row.interact(.{ .name = name, .focusable = false });
    c.node(row.index).semantic = .{ .button = .{ .selected = confirmed } };
    if (active) {
        _ = row.bg(th.tab_selected_background orelse th.surface_pressed);
    } else if (hit.hovered) _ = row.bg(th.surface_hover);
    ui.text(c, name, .{ .truncate = true });
    if (confirmed or item.package_id != null or item.overrides_package) ui.spacer(c);
    if (item.package_id != null or item.overrides_package) {
        ui.text(c, item.package_id orelse locale.text(.theme_local_override), .{
            .color = th.muted,
            .truncate = true,
        });
    }
    if (confirmed) ui.icon(c, .check, null);
    return hit.clicked;
}
