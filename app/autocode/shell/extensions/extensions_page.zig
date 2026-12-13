//! EXT07 extension management page. Shows the host's inventory snapshot and queues one
//! request per input event; the host performs I/O between frames.
const std = @import("std");
const ui = @import("zigui_ui");
const i18n = @import("autocode_i18n");
const Locale = i18n.Locale;

/// An installed package or an available catalog item. Strings are borrowed until the
/// next `Page.rows` replacement.
pub const Row = struct {
    id: []const u8,
    name: []const u8,
    version: []const u8,
    description: []const u8 = "",
    authors: []const u8 = "",
    enabled: bool,
    installed: bool = true,
    bundled: bool = false,
    dev: bool = false,
    languages: bool = false,
    language_servers: bool = false,
    themes: bool = true,
    icon_themes: bool = false,
    embedded_tasks: bool = false,
    /// Error name when the installed copy no longer loads.
    failure: ?[]const u8 = null,
};

pub const Request = union(enum) {
    import,
    install: []const u8,
    enable: []const u8,
    disable: []const u8,
    uninstall: []const u8,
    reimport: []const u8,
    revoke_lsp: []const u8,
};

pub const Status = enum { all, installed, not_installed };
const Category = enum { all, languages, themes, icon_themes };

pub const Page = struct {
    /// Borrowed from the host.
    rows: []const Row = &.{},
    /// Shown above the list until the next action; borrowed from the host.
    notice: ?[]const u8 = null,
    /// No config directory: management is unavailable.
    unavailable: bool = false,
    busy: bool = false,
    requested: ?Request = null,
    status: Status = .all,
    category: Category = .all,
    query: ?ui.EditBuffer = null,
    /// Id whose uninstall button now asks for confirmation; borrowed from `rows`.
    confirm: ?[]const u8 = null,

    pub fn deinit(self: *Page) void {
        if (self.query) |*q| q.deinit();
        self.query = null;
    }

    /// Draws the page into the current pane and returns its preferred focus.
    pub fn draw(self: *Page, c: *ui.Context, locale: Locale) ?ui.Id {
        const th = c.theme;
        const m = th.controls;
        if (self.query == null) self.query = .init(c.gpa);
        c.key("extensions-page");
        const page = ui.div(c).wFull().h(0).grow(1).p(2 * m.gap).gap(m.gap).clip();
        defer page.end();
        var first: ?ui.Id = null;
        {
            const bar = ui.div(c).row().wFull().gap(m.gap).itemsCenter().shrink(0);
            defer bar.end();
            ui.text(c, locale.text(.extensions), .{ .size = th.font_size * 1.5, .weight = .semibold });
            ui.spacer(c);
            const import = ui.button(c, locale.text(if (self.busy) .ext_importing else .ext_import), .{
                .key = "import",
                .disabled = self.busy or self.unavailable,
            });
            if (import.clicked) self.requested = .import;
        }
        if (self.unavailable) {
            ui.text(c, locale.text(.ext_no_config), .{ .color = th.muted, .wrap = true });
            return c.preferredFocusWithin(page.id());
        }
        {
            const bar = ui.div(c).row().wFull().gap(m.gap).itemsCenter().shrink(0);
            defer bar.end();
            {
                const field = ui.div(c).grow(1).shrink(1);
                defer field.end();
                const search = locale.text(.ext_search);
                _ = ui.textField(c, search, &self.query.?, .{ .key = "search", .placeholder = search });
                first = c.preferredFocusWithin(field.id());
            }
            const statuses = [_][]const u8{
                locale.text(.ext_all), locale.text(.ext_installed), locale.text(.ext_not_installed),
            };
            var status: usize = @backingInt(self.status);
            ui.segmented(c, locale.text(.ext_filter), &statuses, &status);
            self.status = @fromBackingInt(@intCast(status));
        }
        {
            const bar = ui.div(c).row().wFull().gap(m.gap).itemsCenter().shrink(0);
            defer bar.end();
            const categories = [_][]const u8{
                locale.text(.ext_all),    locale.text(.ext_languages),
                locale.text(.ext_themes), locale.text(.ext_icon_themes),
            };
            var category: usize = @backingInt(self.category);
            ui.segmented(c, locale.text(.ext_category), &categories, &category);
            self.category = @fromBackingInt(@intCast(category));
        }
        if (self.notice) |text| ui.text(c, text, .{ .color = th.muted, .wrap = true });
        const list = ui.div(c).wFull().h(0).grow(1).gap(m.gap).scrollY();
        defer list.end();
        if (self.rows.len == 0) {
            ui.text(c, locale.text(.ext_empty), .{ .color = th.muted, .wrap = true });
            return first;
        }
        const needle = std.mem.trim(u8, self.query.?.text(), " \t");
        var shown: usize = 0;
        // Failed packages first, so problems are not hidden below a long list.
        for ([_]bool{ true, false }) |failed_pass| for (self.rows) |row| {
            if ((row.failure != null) != failed_pass or !self.visible(row, needle)) continue;
            shown += 1;
            self.card(c, locale, row);
        };
        if (shown == 0) ui.text(c, locale.text(.ext_no_matches), .{ .color = th.muted });
        return first;
    }

    fn visible(self: *const Page, row: Row, needle: []const u8) bool {
        switch (self.status) {
            .all => {},
            .installed => if (!row.installed) return false,
            .not_installed => if (row.installed) return false,
        }
        switch (self.category) {
            .all => {},
            .languages => if (!row.languages) return false,
            .themes => if (!row.themes) return false,
            .icon_themes => if (!row.icon_themes) return false,
        }
        if (needle.len == 0) return true;
        for ([_][]const u8{ row.name, row.id, row.description, row.authors }) |field| {
            if (std.ascii.findIgnoreCase(field, needle) != null) return true;
        }
        return false;
    }

    fn card(self: *Page, c: *ui.Context, locale: Locale, row: Row) void {
        const th = c.theme;
        const m = th.controls;
        c.key(row.id);
        const box = ui.div(c).wFull().shrink(0).p(m.gap * 1.5).gap(m.inset * 2)
            .rounded(th.radius).border(th.border, m.stroke).bg(th.surface);
        defer box.end();
        c.node(box.index).name = row.name;
        c.node(box.index).semantic = .group;
        {
            const top = ui.div(c).row().wFull().gap(m.gap).itemsCenter();
            defer top.end();
            ui.text(c, row.name, .{ .weight = .semibold, .truncate = true });
            ui.text(c, row.version, .{ .color = th.muted });
            if (row.languages) ui.badge(c, locale.text(.ext_languages), .neutral);
            if (row.themes) ui.badge(c, locale.text(.ext_themes), .neutral);
            if (row.icon_themes) ui.badge(c, locale.text(.ext_icon_themes), .neutral);
            if (row.embedded_tasks) ui.badge(c, locale.text(.embedded_tasks), .neutral);
            if (row.dev) ui.badge(c, locale.text(.ext_dev), .neutral);
            if (row.bundled) ui.badge(c, locale.text(.ext_bundled), .neutral);
            if (row.failure != null) {
                ui.badge(c, locale.text(.ext_failed), .warning);
            } else if (row.installed and !row.enabled) {
                ui.badge(c, locale.text(.ext_disabled), .neutral);
            }
            ui.spacer(c);
            self.actions(c, locale, row);
        }
        if (row.description.len != 0) {
            ui.text(c, row.description, .{ .color = th.muted, .truncate = true });
        }
        const detail = if (row.failure) |reason| reason else row.authors;
        if (detail.len != 0) ui.text(c, detail, .{ .size = th.font_size * 0.85, .color = th.muted, .truncate = true });
    }

    fn actions(self: *Page, c: *ui.Context, locale: Locale, row: Row) void {
        if (!row.installed) {
            if (ui.button(c, locale.text(.ext_install), .{
                .key = "install",
                .disabled = self.busy,
            }).clicked) self.requested = .{ .install = row.id };
            return;
        }
        const toggle: Request = if (row.enabled) .{ .disable = row.id } else .{ .enable = row.id };
        const label = locale.text(if (row.enabled) .ext_disable else .ext_enable);
        if (ui.button(c, label, .{ .key = "toggle", .disabled = self.busy }).clicked) {
            self.requested = toggle;
        }
        if (row.language_servers and ui.button(c, locale.text(.lsp_revoke), .{
            .key = "revoke-lsp",
            .variant = .ghost,
            .disabled = self.busy,
        }).clicked) self.requested = .{ .revoke_lsp = row.id };
        if (row.dev and ui.button(c, locale.text(.ext_reimport), .{
            .key = "reimport",
            .variant = .ghost,
            .disabled = self.busy,
        }).clicked) self.requested = .{ .reimport = row.id };
        const confirming = if (self.confirm) |id| std.mem.eql(u8, id, row.id) else false;
        if (ui.button(c, locale.text(if (confirming) .ext_confirm_uninstall else .ext_uninstall), .{
            .key = "uninstall",
            .variant = if (confirming) .primary else .ghost,
            .disabled = self.busy,
        }).clicked) {
            if (confirming) {
                self.requested = .{ .uninstall = row.id };
                self.confirm = null;
            } else self.confirm = row.id;
        }
    }
};
