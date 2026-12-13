//! SettingsWindow's category tree. Titles and section order follow the reference settings data.
const std = @import("std");
const ui = @import("zigui_ui");
const Locale = @import("autocode_i18n").Locale;

const catalog = @import("settings_nav_index.zig");
const title = catalog.title;

pub const Section = catalog.Section;
pub const Title = catalog.Title;
pub const Content = catalog.Content;
pub const Entry = catalog.Entry;

pub const Selection = struct { entry: Entry, focus_content: bool };

pub const Result = struct {
    selection: ?Selection = null,
    focus: ?ui.Id = null,
    focused: bool = false,
    toggle_focus: bool = false,
};

pub const State = struct {
    expanded: std.EnumSet(Section) = .empty,
    /// Explicit navigation reveals its target; normal redraws leave manual scroll alone.
    reveal: bool = true,
    reveal_offset: ?usize = null,
    reset_scroll: bool = false,

    pub fn draw(self: *State, c: *ui.Context, locale: Locale, selected: Entry, query: *ui.EditBuffer, width: f32, height: f32) Result {
        const th = c.theme;
        const m = th.controls;
        const line = c.text.lineHeight(.{ .size = th.font_size });
        const row_h = @max(line, m.icon_size) + 2 * m.button_pad_y;
        const search_h = line + 2 * m.gap;
        const footer_h = 24;
        const padding = 10;
        const nav = ui.div(c).w(width).hFull().p(padding).shrink(0).clip()
            .bg(th.panel_background orelse th.surface);
        defer nav.end();

        const keyboard = c.input.preedit == null and c.input.ime_commit == null;
        const search = locale.text(.settings_search);
        var search_id: ui.Id = undefined;
        const filter = blk: {
            const box = ui.div(c).row().wFull().h(search_h).shrink(0).itemsCenter().gap(4).px(6)
                .rounded(th.radius).border(th.border, m.stroke).bg(th.content_background orelse th.background);
            defer box.end();
            if (width >= 176) ui.icon(c, .search, null);
            const field = ui.div(c).w(0).grow(1);
            const input = ui.textField(c, search, query, .{
                .key = "settings-search",
                .placeholder = search,
                .inset = true,
                .report_navigation = true,
            });
            search_id = c.preferredFocusWithin(field.id()).?;
            field.end();
            if (query.text().len != 0 and ui.iconButton(c, "clear-search", title("Clear settings search", "清除设置搜索").text(locale), .close, .{ .size = @min(24, search_h) }).clicked) {
                query.setText("") catch @panic("settings search: could not clear query");
                self.reset_scroll = true;
                c.setFocus(search_id);
            }
            break :blk input;
        };
        if (filter.changed) self.reset_scroll = true;
        // Do not toggle focus behind an active select or dialog (the toolkit scopes the last Tab order).
        const focus_search = keyboard and c.input.keyPressed(.f, .{ .ctrl = true });
        const focus_toggle = keyboard and c.input.keyPressed(.e, .{ .ctrl = true, .shift = true });
        const shortcuts = (focus_search or focus_toggle) and std.mem.findScalar(ui.Id, c.focus_order.items, search_id) != null;
        if (shortcuts and focus_search) c.setFocus(search_id);
        const toggle_focus = shortcuts and focus_toggle;
        const needle = std.mem.trim(u8, query.text(), " \t\r\n");
        const filtering = needle.len != 0;
        const visible_h = @max(0, height - 2 * padding - search_h - footer_h - m.stroke - 2 * m.inset);
        ui.div(c).h(m.inset).end();
        const area = ui.scrollArea(c, "settings-navigation", visible_h);
        c.node(area.viewport.index).name = title("Settings Navigation", "设置导航").text(locale);
        c.node(area.viewport.index).semantic = .list;
        var entries: [catalog.entry_count]Row = undefined;
        var count: usize = 0;
        var focused: ?usize = null;
        var current: ?usize = null;
        var result: Result = .{ .focus = search_id };
        for (std.meta.tags(Section)) |section| {
            const root: Entry = .{ .section = section };
            const topic_count = catalog.topicCount(section);
            const root_matches = !filtering or root.matches(needle);
            if (!root_matches) {
                for (0..topic_count) |index| {
                    const child: Entry = .{ .section = section, .topic_index = index };
                    if (child.matches(needle)) break;
                } else continue;
            }
            const open = filtering or self.expanded.contains(section);
            entries[count] = drawRow(c, locale, root, selected, row_h, topic_count != 0 and !filtering, open);
            count += 1;
            if (!open) continue;
            for (0..topic_count) |index| {
                const child: Entry = .{ .section = section, .topic_index = index };
                if (filtering and !child.matches(needle)) continue;
                entries[count] = drawRow(c, locale, child, selected, row_h, false, false);
                count += 1;
            }
        }
        if (count == 0) ui.text(c, title("No matching settings.", "没有匹配的设置。").text(locale), .{ .color = th.muted, .wrap = true });
        for (entries[0..count], 0..) |row, index| {
            if (c.focus == row.id) focused = index;
            if (row.entry.section == selected.section and (row.entry.topic_index == null or row.entry.topic_index == selected.topic_index)) current = index;
            if (row.disclose) {
                self.expanded.toggle(row.entry.section);
                c.setFocus(row.id);
                focused = index;
                self.reveal_offset = index;
                if (!self.expanded.contains(row.entry.section) and row.entry.section == selected.section and selected.topic_index != null)
                    result.selection = .{ .entry = row.entry, .focus_content = false };
            } else if (row.activate and (keyboard or c.input.released)) {
                result.selection = .{ .entry = row.entry, .focus_content = true };
            }
        }
        if (self.reset_scroll) {
            area.scrollBy(-c.scrollOffset(area.viewport.id()).y);
            self.reset_scroll = false;
            self.reveal_offset = null;
        }
        if (self.reveal) {
            self.reveal_offset = current;
            self.reveal = false;
        }
        const focus_search_result = count != 0 and (filter.submitted or filter.navigation != null);
        if (focus_search_result) {
            const next = if (filter.navigation == .up) count - 1 else 0;
            const root = entries[next].entry;
            const target = if (next == 0 and !root.matches(needle) and count > 1) 1 else next;
            c.setFocus(entries[target].id);
            self.reveal_offset = target;
            result.selection = .{ .entry = entries[target].entry, .focus_content = filter.submitted };
        } else if (focused) |index| {
            const next = if (!keyboard or result.selection != null) null else self.navigate(c, entries[0..count], index, filtering);
            if (next) |at| {
                c.setFocus(entries[at].id);
                self.reveal_offset = at;
                result.selection = .{ .entry = entries[at].entry, .focus_content = false };
            } else if (c.input.keyPressed(.tab, .{}) or c.input.keyPressed(.tab, .{ .shift = true })) {
                self.reveal_offset = index;
            }
        }
        // Row IDs enter the current tree only after drawing the list.
        const from_nav = c.focusWithin(nav.id());
        if (toggle_focus and !from_nav) {
            if (current) |index| {
                c.setFocus(entries[index].id);
                self.reveal_offset = index;
            } else c.setFocus(search_id);
        }
        if (self.reveal_offset) |index| {
            if (index < count and visible_h > 0) {
                const top = row_h * @as(f32, @floatFromInt(index));
                const offset = c.scrollOffset(area.viewport.id()).y;
                const next = if (top < offset or visible_h <= row_h) top else @max(offset, top + row_h - visible_h);
                area.scrollBy(next - offset);
                // A new viewport/filter has not yet established its scroll bounds.
                if (@abs(c.scrollOffset(area.viewport.id()).y - next) < 0.5) self.reveal_offset = null;
            } else self.reveal_offset = null;
        }
        area.end();
        ui.div(c).h(m.inset).end();
        ui.divider(c);
        result.focused = c.focusWithin(nav.id());
        result.toggle_focus = toggle_focus and from_nav;
        const hint = ui.div(c).row().wFull().h(footer_h).shrink(0).itemsCenter().gap(6).clip();
        defer hint.end();
        ui.text(c, "Ctrl-Shift-E", .{ .mono = true, .size = 10, .color = th.muted });
        ui.text(c, locale.text(if (result.focused) .settings_focus_content else .settings_focus_nav), .{ .size = 11, .color = th.muted, .truncate = true });
        return result;
    }

    fn navigate(self: *State, c: *ui.Context, rows: []const Row, at: usize, filtering: bool) ?usize {
        const entry = rows[at].entry;
        if (c.input.keyPressed(.home, .{})) return 0;
        if (c.input.keyPressed(.end, .{})) return rows.len - 1;
        if (c.input.keyPressed(.up, .{})) return at -| 1;
        if (c.input.keyPressed(.down, .{})) return @min(at + 1, rows.len - 1);
        if (c.input.keyPressed(.left, .{})) {
            if (entry.topic_index != null) {
                var parent = at - 1;
                while (rows[parent].entry.topic_index != null) parent -= 1;
                return parent;
            }
            if (!filtering and self.expanded.contains(entry.section)) {
                self.expanded.remove(entry.section);
                c.changed = true;
                return at;
            }
        }
        if (c.input.keyPressed(.right, .{}) and entry.topic_index == null) {
            if (!filtering and !self.expanded.contains(entry.section) and catalog.topicCount(entry.section) != 0) {
                self.expanded.insert(entry.section);
                c.changed = true;
                return at;
            }
            if (at + 1 < rows.len and rows[at + 1].entry.section == entry.section) return at + 1;
        }
        return null;
    }
};

const Row = struct { entry: Entry, id: ui.Id, disclose: bool, activate: bool };

fn drawRow(c: *ui.Context, locale: Locale, entry: Entry, selected: Entry, height: f32, expandable: bool, expanded: bool) Row {
    const th = c.theme;
    const m = th.controls;
    const label = entry.label(locale);
    c.keyInt(entry.identity());
    const row = ui.div(c).row().wFull().h(height).shrink(0).px(m.inset).gap(m.inset).itemsCenter().rounded(th.radius).clip();
    defer row.end();
    const hit = row.interact(.{ .name = label });
    const active = entry.section == selected.section and entry.topic_index == selected.topic_index;
    c.node(row.index).semantic = .{ .button = .{ .selected = active } };
    if (active or hit.pressed) _ = row.bg(th.surface_pressed) else if (hit.hovered) _ = row.bg(th.surface_hover);
    if (hit.focused) _ = row.border(th.focus, m.focus_width);
    var disclose = false;
    if (entry.topic_index == null and catalog.topicCount(entry.section) != 0) {
        const arrow = ui.div(c).size(height, height).shrink(0).center();
        if (expandable) {
            const name = catalog.disclosures[@backingInt(entry.section)][@intFromBool(expanded)].text(locale);
            disclose = arrow.interact(.{ .name = name, .focusable = false }).clicked;
            c.node(arrow.index).semantic = .{ .button = .{} };
        }
        ui.icon(c, if (expanded) .chevron_down else .chevron_right, null);
        arrow.end();
    } else {
        ui.div(c).w(if (entry.topic_index != null) height + m.gap else height).shrink(0).end();
    }
    ui.text(c, label, .{ .truncate = true });
    return .{ .entry = entry, .id = hit.id, .disclose = disclose, .activate = hit.clicked };
}

test {
    _ = catalog;
}
