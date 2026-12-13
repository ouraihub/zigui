//! Application menu state and command presentation. The shell owns command execution.
const std = @import("std");
const ui = @import("zigui_ui");
const i18n = @import("autocode_i18n");
const settings = @import("autocode_settings_contract");
const Shortcut = settings.Shortcut;

const Shell = @import("../root.zig").Shell;
const workbench_title = @import("../layout/workbench_title.zig");
const catalog = @import("menu_catalog.zig");
pub const Command = catalog.Command;
pub const Commands = std.EnumSet(Command);
const Group = catalog.Group;
const groups = std.enums.values(Group);

pub const Menu = struct {
    open: bool = false,
    group: Group = .app,
    closed_focus: ui.Id = 0,
    pointer: ui.Point = .{ .x = -1, .y = -1 },
    bindings: []const settings.Binding = settings.default_keymap,
    pending: ?struct { key: ui.input.KeyEvent, focus: ui.Id, deadline: u64 } = null,

    /// Replaces the borrowed effective snapshot, including when every shortcut was removed.
    pub fn setKeymap(self: *Menu, bindings: []const settings.Binding) void {
        self.bindings = bindings;
        self.pending = null;
    }

    pub fn shortcut(self: *Menu, c: *ui.Context, blocked: bool, text_field: bool) ?Command {
        const input = &c.input;
        if (blocked or input.preedit != null or input.ime_commit != null or
            input.pressed or input.released or input.secondary_pressed != null or input.text().len != 0)
        {
            self.pending = null;
            return null;
        }
        if (self.pending) |pending| {
            if (pending.focus != c.focus or c.time_ms >= pending.deadline) self.pending = null;
        }
        var index: usize = 0;
        while (index < input.keys_len) {
            const event = input.keys_buf[index];
            const prefix = self.pending;
            self.pending = null;
            if (event.mods.alt_gr or (text_field and fieldOwns(event))) {
                index += 1;
                continue;
            }
            if (prefix) |pending| {
                if (self.lookup(.{ .strokes = .{ pending.key, event }, .len = 2 })) |binding| {
                    if (commandFor(binding)) |command| {
                        consume(input, index);
                        return command;
                    }
                    // An inert exact match must not invoke a separate single-stroke command.
                    index += 1;
                    continue;
                }
            }
            if (self.lookup(.{ .strokes = .{ event, .{ .key = .character } }, .len = 1 })) |binding| {
                if (commandFor(binding)) |command| {
                    consume(input, index);
                    return command;
                }
            } else if (self.hasPrefix(event, text_field)) {
                self.pending = .{ .key = event, .focus = c.focus, .deadline = c.time_ms +| 1500 };
                consume(input, index);
                continue;
            }
            index += 1;
        }
        return null;
    }

    fn consume(input: *ui.input.Input, i: usize) void {
        input.keys_len -= 1;
        std.mem.copyForwards(ui.input.KeyEvent, input.keys_buf[i..input.keys_len], input.keys_buf[i + 1 ..][0 .. input.keys_len - i]);
    }

    fn lookup(self: *const Menu, keys: Shortcut) ?settings.Binding {
        // Snapshots are in last-definition order; both supported contexts apply here.
        var i = self.bindings.len;
        while (i > 0) {
            i -= 1;
            const binding = self.bindings[i];
            const parsed = bindingShortcut(binding) orelse continue;
            if (parsed.len == keys.len and Shortcut.matches(parsed.strokes[0], keys.strokes[0]) and
                (keys.len == 1 or Shortcut.matches(parsed.strokes[1], keys.strokes[1]))) return binding;
        }
        return null;
    }

    fn hasPrefix(self: *const Menu, key: ui.input.KeyEvent, text_field: bool) bool {
        for (self.bindings) |binding| {
            if (commandFor(binding) == null) continue;
            const keys = bindingShortcut(binding) orelse continue;
            if (keys.len == 2 and Shortcut.matches(keys.strokes[0], key) and
                (!text_field or !fieldOwns(keys.strokes[1])) and commandFor(self.lookup(keys).?) != null)
                return true;
        }
        return false;
    }

    fn bindingShortcut(binding: settings.Binding) ?Shortcut {
        if (binding.context.len != 0 and !std.mem.eql(u8, binding.context, "Workspace")) return null;
        return Shortcut.parse(binding.keystrokes);
    }

    fn commandFor(binding: settings.Binding) ?Command {
        return if (binding.action.input == null) Command.fromKeymapAction(binding.action.name) else null;
    }

    /// Ordinary text fields do not claim the entire keyboard. Leave their own edit
    /// keys alone but allow workbench commands (including Close Active and Save As).
    fn fieldOwns(event: ui.input.KeyEvent) bool {
        if (event.mods.alt or event.mods.super) return false;
        return switch (event.key) {
            .enter, .left, .right, .up, .down, .home, .end, .backspace, .delete => true,
            .a, .c, .v => event.mods.ctrl,
            .x, .z => event.mods.ctrl and !event.mods.shift,
            .character => if (event.mods.ctrl) switch (event.character) {
                'a', 'A', 'c', 'C', 'v', 'V' => true,
                'x', 'X', 'z', 'Z' => !event.mods.shift,
                else => false,
            } else true,
            else => false,
        };
    }

    fn shortcutText(self: *const Menu, item: catalog.Item) []const u8 {
        return self.commandShortcut(item.action orelse return item.shortcut);
    }

    /// Returns a live workbench binding, excluding shadowed or unreachable chords.
    pub fn commandShortcut(self: *const Menu, command: Command) []const u8 {
        for (self.bindings) |binding| {
            if (commandFor(binding) != command) continue;
            const keys = bindingShortcut(binding) orelse continue;
            if (commandFor(self.lookup(keys).?) != command) continue;
            if (keys.len == 2 and self.lookup(.{ .strokes = keys.strokes, .len = 1 }) != null) continue;
            return binding.keystrokes;
        }
        return "";
    }

    /// Draws the caption and dropdown. Only an invoked menu item returns a command.
    pub fn draw(
        self: *Menu,
        c: *ui.Context,
        s: *Shell,
        height: f32,
        sidebar_open: bool,
        terminal_open: bool,
        enabled_commands: Commands,
        blocked: bool,
        layout: ui.TitleBarButtonLayout,
    ) ?Command {
        const was_open = self.open;
        const moved = self.pointer.x != c.input.pointer.x or self.pointer.y != c.input.pointer.y;
        self.pointer = c.input.pointer;
        const keys = c.input.preedit == null;
        const locale = s.locale;
        const show_menus = s.workspace.editor_settings.flag(.title_bar_show_menus, null);
        const th = c.theme;
        const m = th.controls;
        const font = th.font_size * 0.8125;
        var select_first = false;
        var x: f32 = 0;
        {
            const caption = if (s.native_caption) ui.beginMenuBar(c, height) else ui.beginTitleBarWithLayout(c, height, layout);
            defer caption.end();
            const leading = ui.div(c).row().w(caption.contentWidth()).hFull().itemsCenter().clip();
            defer leading.end();
            const start = caption.contentStart();
            x = start;
            const keyboard_open = !self.open and !blocked and keys and c.keyboard_target == 0 and c.input.keyPressed(.f10, .{});
            if (!was_open and !((c.input.pressed or c.input.released) and self.inCaption(height))) self.closed_focus = c.focus;
            if (keyboard_open) {
                self.open = true;
                self.group = .app;
                select_first = true;
            }
            if (!show_menus and !self.open) {
                const trigger = ui.iconButton(c, "app-menu-trigger", locale.text(.application_menu), .menu, .{
                    .size = @min(caption.contentWidth(), height),
                    .disabled = blocked,
                });
                if (trigger.clicked) {
                    if (c.input.released) c.focus = self.closed_focus;
                    self.open = true;
                    self.group = .app;
                    select_first = true;
                }
            } else {
                const before = self.group;
                if (was_open and keys and c.input.keyPressed(.left, .{})) self.moveGroup(false);
                if (was_open and keys and c.input.keyPressed(.right, .{})) self.moveGroup(true);
                var widths: [groups.len]f32 = undefined;
                var total: f32 = 0;
                for (groups, &widths) |group, *width| {
                    width.* = c.text.width(group.title(locale), .{ .size = font }) + 2 * m.gap;
                    total += width.*;
                }
                const scale = @min(1, caption.contentWidth() / total);
                var offset = start;
                for (groups, widths) |group, width| {
                    const w = width * scale;
                    c.key(@tagName(group));
                    const box = ui.div(c).size(w, height).shrink(0).center().clip();
                    defer box.end();
                    const title = group.title(locale);
                    const it = box.interact(.{ .name = title, .focusable = !blocked and !was_open });
                    if (!blocked and (it.clicked or (was_open and moved and it.hovered))) {
                        if (!self.open) {
                            if (c.input.released) c.focus = self.closed_focus;
                            self.open = true;
                            select_first = true;
                        }
                        self.group = group;
                    }
                    const selected = self.open and group == self.group;
                    c.node(box.index).semantic = .{ .button = .{ .selected = selected, .disabled = blocked } };
                    if (selected) {
                        x = offset;
                        _ = box.bg(th.tab_selected_background orelse th.surface);
                    } else if (!blocked and (it.hovered or it.focused)) {
                        _ = box.bg(th.surface_hover);
                    }
                    offset += w;
                    ui.text(c, title, .{ .size = font, .truncate = true });
                }
                select_first = select_first or before != self.group;
                // A press in the title content dismisses without activating it.
                if (was_open and c.input.pressed and self.inCaption(height) and
                    self.pointer.x >= offset and self.pointer.x < start + caption.contentWidth()) self.open = false;
            }
            if (self.open != was_open) c.changed = true;
            if (!self.open and !was_open) {
                if (workbench_title.drawItems(s, c, height, blocked)) |cmd| return cmd;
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
                const label = self.shortcutText(item);
                const keys_w = if (label.len == 0) 0 else c.text.width(label, .{ .size = font });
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
            const label = self.shortcutText(item);
            if (label.len != 0) {
                ui.spacer(c);
                ui.text(c, label, .{ .size = font, .color = th.muted });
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

    fn inCaption(self: *const Menu, height: f32) bool {
        return self.pointer.y >= 0 and self.pointer.y < height;
    }

    fn moveGroup(self: *Menu, forward: bool) void {
        const current: usize = @backingInt(self.group);
        const step = if (forward) 1 else groups.len - 1;
        self.group = groups[(current + step) % groups.len];
    }
};
