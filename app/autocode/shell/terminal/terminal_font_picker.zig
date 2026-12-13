//! Search and select installed terminal fonts without retaining frame data.
const std = @import("std");
const ui = @import("zigui_ui");
const Locale = @import("autocode_i18n").Locale;

pub const Picker = struct {
    open: bool = false,
    query: ?ui.EditBuffer = null,
    index: usize = 0,
    terminal: bool = true,

    pub fn deinit(self: *Picker) void {
        if (self.query) |*query| query.deinit();
        self.query = null;
    }

    /// Returns a family borrowed from the installed catalog, or null without a selection.
    pub fn draw(self: *Picker, c: *ui.Context, locale: Locale, families: []const []const u8) ?[]const u8 {
        const m = c.theme.controls;
        const line = c.text.lineHeight(c.theme.textStyle(.{}));
        const row_height = line + 2 * m.button_pad_y;
        const chrome = line + row_height + 5 * m.gap;
        const height = @min(c.size.h, chrome + 8 * row_height);
        const popup = ui.dialog(c, "terminal-font-picker", &self.open, .{ .w = 420, .h = height }) orelse {
            self.deinit();
            return null;
        };
        defer popup.end();
        popup.setName(if (self.terminal)
            (if (locale == .zh_cn) "选择终端字体族" else "Choose terminal font family")
        else if (locale == .zh_cn) "选择字体族" else "Choose font family");
        if (self.query == null) {
            self.query = .init(c.gpa);
            self.index = 0;
        }
        const search = if (locale == .zh_cn) "搜索字体" else "Search fonts";
        const field = ui.textField(c, search, &self.query.?, .{
            .key = "font-search",
            .placeholder = search,
            .report_navigation = true,
        });
        if (c.focus == 0) c.setFocus(field.id);
        const needle = std.mem.trim(u8, self.query.?.text(), " \t");
        var matches: std.ArrayList([]const u8) = .empty;
        for (families) |family| {
            if (needle.len != 0 and std.ascii.findIgnoreCase(family, needle) == null) continue;
            matches.append(c.alloc(), family) catch @panic("font picker: out of memory");
        }
        if (matches.items.len == 0) {
            ui.text(c, if (locale == .zh_cn) "没有匹配的字体" else "No matching fonts", .{ .color = c.theme.muted });
            return null;
        }
        if (field.changed) self.index = 0;
        const last = matches.items.len - 1;
        self.index = @min(self.index, last);
        if (!field.composing) {
            if (field.navigation) |direction| self.index = switch (direction) {
                .up => if (self.index == 0) last else self.index - 1,
                .down => if (self.index == last) 0 else self.index + 1,
            };
            if (field.submitted) {
                popup.dismiss();
                return matches.items[self.index];
            }
        }
        const reveal = if (field.changed or field.navigation != null) self.index else null;
        const list = ui.virtualListReveal(c, "installed-fonts", matches.items.len, row_height, @max(0, height - chrome), reveal);
        defer list.end();
        for (list.first..list.stop) |i| {
            const family = matches.items[i];
            c.key(family);
            const row = ui.div(c).wFull().h(row_height).px(m.gap).justifyCenter().rounded(c.theme.radius).clip();
            defer row.end();
            const hit = row.interact(.{ .name = family });
            c.node(row.index).semantic = .{ .button = .{ .selected = self.index == i } };
            if (self.index == i or hit.hovered) _ = row.bg(c.theme.surface_hover);
            if (hit.focused) _ = row.border(c.theme.focus, m.focus_width);
            ui.text(c, family, .{ .font = .{ .family = family }, .truncate = true });
            if (hit.clicked) {
                popup.dismiss();
                return family;
            }
        }
        return null;
    }
};
