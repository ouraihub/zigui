//! Activity rail management menu.
const ui = @import("zigui_ui");
const app_menu = @import("app_menu.zig");
const Command = app_menu.Command;
const Shell = @import("../root.zig").Shell;
const std = @import("std");
const tr = @import("../settings/settings_content.zig").localized;
const ShellShortcut = @import("autocode_settings_contract").Shortcut;

pub const Menu = struct {
    open: bool = false,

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
        const right = @import("../layout/activity_bar.zig").onRight(shell);
        const pos: ui.Point = .{ .x = if (right) gear.x - width else gear.x + gear.w, .y = gear.y + gear.h - size.h };
        const popup = ui.contextMenu(c, "manage-popup", &self.open, anchor, pos, size) orelse return null;
        defer popup.end();
        popup.setName(tr(locale, "Manage menu", "管理菜单"));
        _ = popup.panel.p(pad).gap(0).scrollY().bg(th.title_background orelse th.surface);
        const enabled = @import("../navigation/navigation.zig").enabled(shell);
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
};
