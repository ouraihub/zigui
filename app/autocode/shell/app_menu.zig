//! Application menu state and command presentation. The shell owns command execution.
const ui = @import("zigui_ui");
const i18n = @import("autocode_i18n");

const catalog = @import("menu_catalog.zig");
pub const Command = catalog.Command;
pub const Commands = @import("std").EnumSet(Command);
const Group = catalog.Group;
const groups = @import("std").enums.values(Group);

pub const Menu = struct {
    open: bool = false,
    group: Group = .app,
    closed_focus: ui.Id = 0,
    pointer: ui.Point = .{ .x = -1, .y = -1 },
    chord: bool = false,

    /// Dispatches only connected shortcuts; Ctrl+K is consumed by the next input.
    pub fn shortcut(self: *Menu, input: *const ui.input.Input, blocked: bool) ?Command {
        if (blocked or input.preedit != null or input.ime_commit != null or input.pressed) {
            self.chord = false;
            return null;
        }
        for (input.keys()) |event| {
            const prefix = self.chord;
            self.chord = false;
            if (event.mods == (ui.input.Mods{ .alt = true })) switch (event.key) {
                .left => return .go_back,
                .right => return .go_forward,
                else => {},
            };
            if (event.key == .f1 and event.mods == (ui.input.Mods{})) return .command_palette;
            if (event.mods == (ui.input.Mods{ .ctrl = true })) switch (event.key) {
                .k => self.chord = true,
                .o => return if (prefix) .open_folder else .open_file,
                .s => if (prefix) return .view_keymap,
                .t => if (prefix) return .select_theme,
                .comma => return .open_settings,
                .e, .p => if (!prefix) return .go_to_file,
                .f => if (!prefix) return .find_document,
                .g => if (!prefix) return .go_to_line,
                .q => return .quit,
                .r => if (!prefix) return .open_recent,
                else => {},
            } else if (event.mods == (ui.input.Mods{ .ctrl = true, .shift = true })) switch (event.key) {
                .x => return .open_extensions,
                .p => return .command_palette,
                .f => return .find_project,
                .w => return .close_window,
                else => {},
            };
        }
        if (input.text().len != 0) self.chord = false;
        return null;
    }

    /// Draws the caption and dropdown. Only an invoked menu item returns a command.
    pub fn draw(
        self: *Menu,
        c: *ui.Context,
        locale: i18n.Locale,
        title: []const u8,
        height: f32,
        sidebar_open: bool,
        terminal_open: bool,
        enabled_commands: Commands,
        blocked: bool,
    ) ?Command {
        const was_open = self.open;
        const moved = self.pointer.x != c.input.pointer.x or self.pointer.y != c.input.pointer.y;
        self.pointer = c.input.pointer;
        const keys = c.input.preedit == null;
        const th = c.theme;
        const m = th.controls;
        const font = th.font_size * 0.8125;
        var select_first = false;
        var x: f32 = 0;
        {
            const caption = ui.beginTitleBar(c, height);
            defer caption.end();
            const leading = ui.div(c).row().wFull().hFull().itemsCenter().clip();
            defer leading.end();
            if (!self.open) {
                const side = @min(caption.contentWidth(), height);
                const trigger = ui.iconButton(c, "app-menu-trigger", locale.text(.application_menu), .menu, .{
                    .size = side,
                    .disabled = blocked,
                });
                const trigger_id = trigger.id;
                // Pointer-down focuses the trigger before the click is delivered on release.
                if (!(c.input.pressed and c.focus == trigger_id) and
                    !(c.input.released and c.focus == trigger_id)) self.closed_focus = c.focus;
                const keyboard_open = !blocked and keys and c.keyboard_target == 0 and
                    c.input.keyPressed(.f10, .{});
                if (trigger.clicked or keyboard_open) {
                    if (c.input.released) c.focus = self.closed_focus;
                    self.open = true;
                    self.group = .app;
                    select_first = true;
                    c.changed = true;
                }
                const label = ui.div(c).row().wFull().px(m.inset).itemsCenter().clip();
                defer label.end();
                ui.text(c, title, .{ .size = font, .truncate = true });
            } else {
                const before = self.group;
                if (keys and c.input.keyPressed(.left, .{})) self.moveGroup(false);
                if (keys and c.input.keyPressed(.right, .{})) self.moveGroup(true);
                var widths: [groups.len]f32 = undefined;
                var total: f32 = 0;
                for (groups, &widths) |group, *width| {
                    width.* = c.text.width(group.title(locale), .{ .size = font }) + 2 * m.gap;
                    total += width.*;
                }
                const scale = @min(1, caption.contentWidth() / total);
                var offset: f32 = 0;
                for (groups, widths) |group, width| {
                    const w = width * scale;
                    c.key(@tagName(group));
                    const box = ui.div(c).size(w, height).center().clip();
                    defer box.end();
                    const it = box.interact(.{ .name = group.title(locale), .focusable = false });
                    c.node(box.index).semantic = .{ .button = .{ .selected = group == self.group } };
                    if (it.clicked or (moved and it.hovered)) self.group = group;
                    if (group == self.group) {
                        x = offset;
                        _ = box.bg(th.tab_selected_background orelse th.surface);
                    }
                    offset += w;
                    ui.text(c, group.title(locale), .{ .size = font, .truncate = true });
                }
                select_first = before != self.group;
                // Caption space outside the menu groups dismisses without invoking a row.
                if (c.input.pressed and self.pointer.y >= 0 and self.pointer.y < height and
                    self.pointer.x >= offset) self.open = false;
            }
        }
        defer if (was_open or self.open) {
            // The menu owns this event, including the input that dismissed it.
            c.input.clearEvents();
            c.clicked = 0;
        };
        if (!self.open) {
            _ = ui.menuBelow(c, "app-menu-popup", &self.open, .{ .h = height }, .{});
            return null;
        }
        const items = self.group.items();
        const row_height = @max(22, c.text.lineHeight(.{ .size = font }) + m.inset);
        const rule_height = 2 * m.inset + m.stroke;
        var content_h: f32 = 0;
        var width: f32 = 218;
        for (items) |item| {
            if (item.action == null and item.names == null) {
                content_h += rule_height;
            } else {
                content_h += row_height;
                const name_w = c.text.width(item.title(locale), .{ .size = font });
                const keys_w = if (item.shortcut.len == 0) 0 else c.text.width(item.shortcut, .{ .size = font });
                width = @max(width, name_w + keys_w + 5 * m.gap + 2 * m.inset + m.icon_size);
            }
        }
        const size: ui.Size = .{ .w = width, .h = content_h + 2 * m.inset };
        const popup = ui.menuBelow(c, "app-menu-popup", &self.open, .{ .x = x, .h = height }, size) orelse return null;
        defer popup.end();
        _ = popup.panel.p(m.inset).gap(0).bg(th.title_background orelse th.surface);
        const visible_h = @min(content_h, @max(0, c.size.h - height - 2 * m.inset));
        const area = ui.scrollArea(c, "app-menu-rows", visible_h);
        defer area.end();
        const Row = struct { id: ui.Id, y: f32 };
        var rows: [catalog.max_items]Row = undefined;
        var y: f32 = 0;
        var count: usize = 0;
        var focused: ?usize = null;
        for (items, 0..) |item, index| {
            if (item.action == null and item.names == null) {
                const strip = ui.div(c).wFull().h(rule_height).shrink(0).justifyCenter();
                ui.divider(c);
                strip.end();
                y += rule_height;
                continue;
            }
            const name = item.title(locale);
            const enabled = if (item.action) |command| enabled_commands.contains(command) else false;
            c.keyInt(@as(u64, @backingInt(self.group)) * catalog.max_items + index);
            const row = ui.div(c).row().wFull().h(row_height).shrink(0).px(m.gap)
                .gap(m.gap).itemsCenter().rounded(th.radius).clip();
            defer row.end();
            const checked: ?bool = if (item.action) |command| switch (command) {
                .sidebar => sidebar_open,
                .terminal => terminal_open,
                else => null,
            } else null;
            c.node(row.index).name = name;
            c.node(row.index).semantic = .{ .button = .{ .selected = checked, .disabled = !enabled } };
            if (enabled) {
                const it = row.interact(.{});
                rows[count] = .{ .id = it.id, .y = y };
                if (it.focused) focused = count;
                count += 1;
                if (it.pressed or it.focused or it.hovered)
                    _ = row.bg(if (it.pressed) th.surface_pressed else th.surface_hover);
                if (it.clicked) {
                    popup.dismiss();
                    return item.action;
                }
            }
            y += row_height;
            if (checked) |value| {
                if (value) ui.icon(c, .check, null) else ui.div(c).w(m.icon_size).shrink(0).end();
            }
            ui.text(c, name, .{
                .size = font,
                .truncate = true,
                .color = if (enabled) th.text else th.muted,
            });
            if (!enabled) c.node(c.node(row.index).first_child).name = null;
            if (item.shortcut.len != 0) {
                ui.spacer(c);
                ui.text(c, item.shortcut, .{ .size = font, .color = th.muted });
            }
        }
        if (count == 0 or visible_h == 0) {
            c.setFocus(0);
            return null;
        }
        const next = if (select_first) 0 else if (keys and c.input.keyPressed(.down, .{}))
            if (focused) |i| (i + 1) % count else 0
        else if (keys and c.input.keyPressed(.up, .{}))
            if (focused) |i| (i + count - 1) % count else count - 1
        else
            focused orelse 0;
        const target = rows[next];
        c.setFocus(target.id);
        if (select_first or focused != next) {
            const offset = c.scrollOffset(area.viewport.id()).y;
            if (target.y < offset) area.scrollBy(target.y - offset) else if (target.y + row_height > offset + visible_h)
                area.scrollBy(target.y + row_height - offset - visible_h);
        }
        return null;
    }

    fn moveGroup(self: *Menu, forward: bool) void {
        const current: usize = @backingInt(self.group);
        const step = if (forward) 1 else groups.len - 1;
        self.group = groups[(current + step) % groups.len];
    }
};
