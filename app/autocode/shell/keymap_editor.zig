//! Workspace shortcut editor. The host validates and persists the user's request.
const std = @import("std");
const ui = @import("zigui_ui");
const Locale = @import("autocode_i18n").Locale;
const contract = @import("autocode_settings_contract");
const Command = @import("menu_catalog.zig").Command;
const tr = @import("settings_content.zig").localized;

pub const Editor = struct {
    draft: ?ui.EditBuffer = null,
    command: Command = .command_palette,
    requested: ?contract.KeymapEdit = null,
    file_requested: bool = false,
    reload_requested: bool = false,
    status: enum { idle, saved, failed } = .idle,

    pub fn deinit(self: *Editor) void {
        if (self.draft) |*value| value.deinit();
        self.* = .{};
    }

    pub fn draw(self: *Editor, c: *ui.Context, locale: Locale, bindings: []const contract.Binding) void {
        if (self.draft == null) {
            self.draft = .init(c.gpa);
            self.draft.?.max_bytes = 128;
            self.draft.?.reject_nul = true;
        }
        const m = c.theme.controls;
        const h = c.text.lineHeight(c.theme.textStyle(.{})) + 2 * m.button_pad_y;
        const actions = std.enums.values(Command);
        var labels: [actions.len][]const u8 = undefined;
        for (actions, &labels) |action, *label| label.* = locale.text(action.label());
        const form = ui.div(c).wFull().gap(m.inset).shrink(0);
        defer form.end();
        const name = tr(locale, "Shortcut sequence", "快捷键序列");
        const field = ui.textField(c, name, &self.draft.?, .{
            .key = "sequence",
            .placeholder = tr(locale, "e.g. ctrl-alt-p or ctrl-k ctrl-s", "例如 ctrl-alt-p 或 ctrl-k ctrl-s"),
            .padding = m.inset,
        });
        if (field.changed) self.status = .idle;
        const keys = std.mem.trim(u8, self.draft.?.text(), " \t\r\n");
        const sequence = contract.Shortcut.parse(keys);
        const valid = sequence != null;
        const prior = if (sequence) |parsed| matching(bindings, parsed) else null;
        const controls = ui.div(c).row().wFull().h(h).gap(m.inset).shrink(0).scrollX();
        const choice = ui.select(c, tr(locale, "Shortcut command", "快捷键命令"), &labels, @backingInt(self.command), .{
            .key = "command",
            .width = @min(210, c.size.w * 0.42),
            .height = h,
        });
        if (choice.picked) |index| {
            self.command = actions[index];
            self.status = .idle;
        }
        const bind = ui.button(c, if (prior != null) tr(locale, "Replace shortcut", "替换快捷键") else tr(locale, "Add shortcut", "添加快捷键"), .{ .key = "bind", .disabled = !valid, .height = h });
        const remove = ui.button(c, tr(locale, "Unbind", "取消绑定"), .{ .key = "unbind", .disabled = prior == null, .height = h });
        controls.end();
        if (bind.clicked or remove.clicked) self.requested = .{
            .keys = keys,
            .action = if (remove.clicked) null else self.command.keymapAction(),
        };
        const status = if (keys.len != 0 and !valid)
            tr(locale, "Enter a supported key combination, e.g. ctrl-alt-p.", "请输入支持的组合键，例如 ctrl-alt-p。")
        else switch (self.status) {
            .saved => tr(locale, "Keymap updated.", "快捷键已更新。"),
            .failed => tr(locale, "Could not update the keymap. No changes were applied.", "无法更新键位映射；未应用更改。"),
            .idle => if (prior) |binding| std.fmt.allocPrint(c.alloc(), "{s} {s}", .{
                tr(locale, "Currently bound to:", "当前绑定："),
                if (Command.fromKeymapAction(binding.action.name)) |command|
                    locale.text(command.label())
                else
                    binding.action.name,
            }) catch @panic("keymap: out of memory") else tr(locale, "Edits apply to workbench commands.", "更改适用于工作台命令。"),
        };
        ui.text(c, status, .{ .truncate = true, .color = c.theme.muted });
    }
};

fn matching(bindings: []const contract.Binding, parsed: contract.Shortcut) ?contract.Binding {
    var it = std.mem.reverseIterator(bindings);
    while (it.next()) |binding| {
        if (binding.context.len != 0 and !std.mem.eql(u8, binding.context, "Workspace")) continue;
        if (contract.Shortcut.parse(binding.keystrokes)) |existing| {
            if (std.meta.eql(existing, parsed)) return binding;
        }
    }
    return null;
}

test "editor can remove or replace a normalized shortcut" {
    const t = std.testing;
    const Scene = struct {
        editor: Editor = .{},

        fn view(self: *@This(), c: *ui.Context) void {
            self.editor.draw(c, .en, &.{.{
                .context = "",
                .keystrokes = "ctrl-shift-p",
                .action = .{ .name = Command.command_palette.keymapAction() },
                .use_key_equivalents = false,
            }});
        }
    };
    var scene: Scene = .{};
    defer scene.editor.deinit();
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 720, .h = 320 } });
    defer tester.deinit();
    tester.frame(ui.View.init(&scene, Scene.view));
    try tester.click("Shortcut sequence");
    tester.typeText("Shift+Ctrl+P");
    try tester.click("Unbind");
    try t.expectEqualStrings("Shift+Ctrl+P", scene.editor.requested.?.keys);
    try t.expect(scene.editor.requested.?.action == null);
    scene.editor.requested = null;
    try tester.click("Replace shortcut");
    try t.expectEqualStrings(Command.command_palette.keymapAction(), scene.editor.requested.?.action.?);
}
