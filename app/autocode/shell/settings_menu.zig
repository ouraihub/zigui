//! Management menu and workbench shortcut editor.
const ui = @import("zigui_ui");
const i18n = @import("autocode_i18n");
const app_menu = @import("app_menu.zig");
const Command = app_menu.Command;
const Shell = @import("root.zig").Shell;
const std = @import("std");
const Binding = @import("autocode_settings_contract").Binding;
const Editor = @import("keymap_editor.zig").Editor;
const tr = @import("settings_content.zig").localized;
const ShellShortcut = @import("autocode_settings_contract").Shortcut;

pub const Menu = struct {
    open: bool = false,
    keymap_open: bool = false,
    editor: Editor = .{},
    editing: bool = false,
    /// Borrowed immutable startup bindings. The config must outlive the shell view.
    bindings: []const Binding = &.{},

    /// Draws the activity rail menu and returns only the chosen command.
    pub fn draw(self: *Menu, c: *ui.Context, shell: *const Shell, anchor: ui.Id) ?Command {
        if (!self.open) return null;
        const gear = c.rectOf(anchor) orelse return null;
        const locale = shell.locale;
        const th = c.theme;
        const pad = th.controls.inset;
        const font = th.font_size * 0.875;
        const style = th.textStyle(.{ .size = font });
        const row_h = @max(22, c.text.lineHeight(style) + 2 * pad);
        const rows = [_]struct { cmd: Command, en: []const u8, zh: []const u8 }{
            .{ .cmd = .open_settings, .en = "Settings", .zh = "设置" },
            .{ .cmd = .view_keymap, .en = "Keymap", .zh = "键位映射" },
            .{ .cmd = .select_theme, .en = "Themes…", .zh = "主题…" },
            .{ .cmd = .select_icon_theme, .en = "Icon Themes…", .zh = "图标主题…" },
            .{ .cmd = .open_extensions, .en = "Extensions", .zh = "扩展" },
        };
        var shortcuts: [rows.len][128]u8 = undefined;
        var lengths: [rows.len]usize = undefined;
        var width: f32 = 188;
        for (rows, &shortcuts, &lengths) |item, *buf, *len| {
            const binding = shell.menu.commandShortcut(item.cmd);
            const label = if (ShellShortcut.parse(binding)) |shortcut| shortcut.format(buf) else "";
            len.* = label.len;
            for (buf[0..len.*], 0..) |*ch, i| {
                if (i == 0 or buf[i - 1] == ' ' or buf[i - 1] == '-') ch.* = std.ascii.toUpper(ch.*);
            }
            width = @max(width, c.text.width(tr(locale, item.en, item.zh), style) +
                c.text.width(buf[0..len.*], style) + 2 * pad + 4 * th.controls.gap);
        }
        const size: ui.Size = .{ .w = width, .h = rows.len * row_h + 2 * pad };
        const right = @import("activity_bar.zig").onRight(shell);
        const pos: ui.Point = .{ .x = if (right) gear.x - width else gear.x + gear.w, .y = gear.y + gear.h - size.h };
        const popup = ui.contextMenu(c, "manage-popup", &self.open, anchor, pos, size) orelse return null;
        defer popup.end();
        popup.setName(tr(locale, "Manage menu", "管理菜单"));
        _ = popup.panel.p(pad).gap(0).scrollY().bg(th.title_background orelse th.surface);
        const enabled = @import("navigation.zig").enabled(shell);
        var focusable: [rows.len]ui.Id = undefined;
        var count: usize = 0;
        var focused: ?usize = null;
        for (rows, &shortcuts, lengths) |item, *buf, len| {
            const name = tr(locale, item.en, item.zh);
            const available = enabled.contains(item.cmd);
            c.key(@tagName(item.cmd));
            const box = ui.div(c).row().wFull().h(row_h).shrink(0).px(th.controls.gap)
                .gap(th.controls.gap).itemsCenter().rounded(th.radius).clip();
            defer box.end();
            c.node(box.index).name = name;
            c.node(box.index).semantic = .{ .button = .{ .disabled = !available } };
            if (available) {
                const hit = box.interact(.{});
                focusable[count] = hit.id;
                if (hit.focused) focused = count;
                count += 1;
                if (hit.focused or hit.hovered or hit.pressed) _ = box.bg(if (hit.pressed) th.surface_pressed else th.surface_hover);
                if (hit.clicked) {
                    popup.dismiss();
                    return item.cmd;
                }
            }
            ui.text(c, name, .{ .size = font, .truncate = true, .color = if (available) th.text else th.muted });
            if (!available) c.node(c.node(box.index).first_child).name = null;
            if (len != 0) {
                ui.spacer(c);
                // Width measurement uses stack storage; paint borrows frame storage.
                ui.text(c, c.alloc().dupe(u8, buf[0..len]) catch @panic("menu shortcut allocation"), .{ .size = font, .color = th.muted });
            }
        }
        if (count != 0 and c.input.preedit == null and c.input.ime_commit == null) {
            const i = focused orelse 0;
            const next = if (c.input.keyPressed(.down, .{})) (i + 1) % count else if (c.input.keyPressed(.up, .{})) (i + count - 1) % count else i;
            c.setFocus(focusable[next]);
            if (focused != next or c.input.keyPressed(.tab, .{}) or c.input.keyPressed(.tab, .{ .shift = true }))
                _ = c.revealScrollChild(popup.panel.id(), focusable[next]);
        }
        return null;
    }

    /// Shows the active keymap and lets the user edit workbench shortcuts.
    pub fn drawKeymap(self: *Menu, c: *ui.Context, locale: i18n.Locale) void {
        const m = c.theme.controls;
        const row_h = buttonHeight(c);
        const panel_h = @min(c.size.h, 14 * row_h + 5 * m.gap);
        const dialog = ui.dialog(c, "keymap-viewer", &self.keymap_open, .{
            .w = 720,
            .h = panel_h,
        }) orelse {
            if (!self.keymap_open) {
                self.editor.deinit();
                self.editing = false;
            }
            return;
        };
        defer dialog.end();
        dialog.setName(locale.text(.keymap_title));
        {
            const heading = ui.div(c).row().wFull().h(row_h).shrink(0).gap(m.gap).itemsCenter();
            defer heading.end();
            ui.text(c, locale.text(.keymap_title), .{ .weight = .semibold, .truncate = true });
            ui.spacer(c);
            if (ui.button(c, if (self.editing) tr(locale, "Bindings", "绑定列表") else tr(locale, "Edit shortcuts", "编辑快捷键"), .{ .key = "toggle-editor", .truncate = true }).clicked) {
                self.editing = !self.editing;
                c.changed = true;
            }
            if (ui.button(c, locale.text(.keymap_close), .{
                .key = "close",
                .truncate = true,
            }).clicked) {
                dialog.dismiss();
                return;
            }
        }
        if (c.focus == 0) c.setFocus(c.preferredFocusWithin(dialog.panel.id()) orelse 0);
        if (self.editing) {
            const form = ui.div(c).wFull().h(0).grow(1).scrollY().gap(m.gap);
            defer form.end();
            self.editor.draw(c, locale, self.bindings);
            const files = ui.div(c).row().wFull().gap(m.gap).scrollX();
            defer files.end();
            if (ui.button(c, tr(locale, "Edit keymap.json", "编辑 keymap.json"), .{ .key = "json", .truncate = true }).clicked)
                self.editor.file_requested = true;
            if (ui.button(c, tr(locale, "Reload keybindings", "重新加载快捷键"), .{ .key = "reload", .truncate = true }).clicked)
                self.editor.reload_requested = true;
            return;
        }
        if (self.bindings.len == 0) {
            ui.text(c, locale.text(.keymap_empty), .{ .color = c.theme.muted, .wrap = true });
            return;
        }
        const note_h = 2 * c.text.lineHeight(.{ .size = c.theme.font_size });
        {
            const note = ui.div(c).wFull().h(note_h).shrink(0).clip();
            defer note.end();
            ui.text(c, tr(locale, "Loaded bindings. Only supported workbench commands and contexts run here.", "已加载的绑定。仅支持的工作台命令和上下文会生效。"), .{ .color = c.theme.muted, .wrap = true });
        }
        row(c, row_h, .{
            locale.text(.keymap_keys),
            locale.text(.keymap_action),
            locale.text(.keymap_context),
        }, true);
        const list = ui.virtualList(
            c,
            "keymap-bindings",
            self.bindings.len,
            row_h,
            @max(0, panel_h - 2 * row_h - note_h - 5 * m.gap),
        );
        defer list.end();
        if (c.input.keyPressed(.up, .{})) list.area.scrollBy(-row_h);
        if (c.input.keyPressed(.down, .{})) list.area.scrollBy(row_h);
        const full = row_h * @as(f32, @floatFromInt(self.bindings.len));
        if (c.input.keyPressed(.home, .{})) list.area.scrollBy(-full);
        if (c.input.keyPressed(.end, .{})) list.area.scrollBy(full);
        for (self.bindings[list.first..list.stop], list.first..) |binding, index| {
            // The ordinal is fixed for the lifetime of this immutable snapshot.
            c.keyInt(index);
            row(c, row_h, .{
                binding.keystrokes,
                binding.action.name,
                if (binding.context.len == 0) locale.text(.keymap_global) else binding.context,
            }, false);
        }
    }
};

fn buttonHeight(c: *ui.Context) f32 {
    return c.text.lineHeight(c.theme.textStyle(.{})) + 2 * c.theme.controls.button_pad_y;
}

fn row(c: *ui.Context, height: f32, columns: [3][]const u8, header: bool) void {
    const m = c.theme.controls;
    const box = ui.div(c).row().wFull().h(height).shrink(0).px(m.inset)
        .gap(m.gap).itemsCenter().clip();
    defer box.end();
    if (header) _ = box.bg(c.theme.background);
    for (columns, [_]f32{ 1, 1.4, 1 }, 0..) |label, width, index| {
        const cell = ui.div(c).w(0).grow(width).clip();
        defer cell.end();
        ui.text(c, label, .{
            .weight = if (header) .semibold else .regular,
            .color = if (!header and index == 2) c.theme.muted else c.theme.text,
            .mono = !header and index == 0,
            .truncate = true,
        });
    }
}
