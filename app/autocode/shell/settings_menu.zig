//! Management menu and workbench shortcut editor.
const ui = @import("zigui_ui");
const i18n = @import("autocode_i18n");
const Command = @import("app_menu.zig").Command;
const Binding = @import("autocode_settings_contract").Binding;
const Editor = @import("keymap_editor.zig").Editor;
const tr = @import("settings_content.zig").localized;

pub const Menu = struct {
    open: bool = false,
    keymap_open: bool = false,
    editor: Editor = .{},
    editing: bool = false,
    /// Borrowed immutable startup bindings. The config must outlive the shell view.
    bindings: []const Binding = &.{},

    /// Draws the activity rail menu and returns only the chosen command.
    pub fn draw(self: *Menu, c: *ui.Context, locale: i18n.Locale, anchor: ui.Id) ?Command {
        const m = c.theme.controls;
        const row_h = buttonHeight(c);
        const popup = ui.menu(c, "manage-popup", &self.open, anchor, .{
            .w = 230,
            .h = 7 * row_h + 8 * m.gap,
        }) orelse return null;
        defer popup.end();
        _ = popup.panel.scrollY();
        for ([_]Command{
            .open_settings,        .select_theme,        .select_icon_theme, .view_keymap, .open_extensions,
            .open_coding_partners, .open_model_services,
        }) |command| {
            if (ui.button(c, locale.text(command.label()), .{
                .key = @tagName(command),
                .variant = .ghost,
                .truncate = true,
            }).clicked) {
                popup.dismiss();
                return command;
            }
        }
        if (c.focus == 0) c.setFocus(c.preferredFocusWithin(popup.panel.id()) orelse 0);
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
