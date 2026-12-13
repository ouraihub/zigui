//! History row menus and explicit rename/delete dialogs. Session indices are stable.
const ui = @import("zigui_ui");
const Conversation = @import("conversation.zig").Conversation;
const Locale = @import("autocode_i18n").Locale;
const tr = @import("../settings/settings_content.zig").localized;
const std = @import("std");
pub const State = struct {
    menu: bool = false,
    dialog: bool = false,
    target: usize = 0,
    anchor: ui.Id = 0,
    position: ui.Point = .{},
    rename: ?ui.EditBuffer = null,
    showing_saved: bool = false,
    collapsed: bool = false,
    notice: ?enum { rename_failed, fork_failed, copy_failed } = null,
    delete_request: ?usize = null,

    pub fn open(s: *const State) bool {
        return s.menu or s.dialog;
    }

    pub fn deinit(s: *State) void {
        if (s.rename) |*buffer| buffer.deinit();
        s.rename = null;
    }

    pub fn dismiss(s: *State) void {
        s.menu = false;
        s.dialog = false;
        s.deinit();
    }

    pub fn row(s: *State, c: *ui.Context, index: usize, hit: ui.input.Interaction) void {
        if (s.open() or c.modal_scope != std.math.maxInt(u32) or c.input.preedit != null or c.input.ime_commit != null) return;
        if ((hit.hovered and c.input.secondary_pressed == .right) or (hit.focused and c.input.keyPressed(.f10, .{ .shift = true }))) {
            s.target = index;
            s.anchor = hit.id;
            s.position = if (c.input.secondary_pressed == .right) c.input.pointer else if (c.rectOf(hit.id)) |r| .{ .x = r.x + 12, .y = r.y + r.h } else .{};
            s.menu = true;
            s.notice = null;
            c.setFocus(hit.id);
            c.changed = true;
        }
    }

    pub fn draw(s: *State, chat: *Conversation, c: *ui.Context, locale: Locale) bool {
        const session = chat.sessionAt(s.target);
        const title = @import("conversation_sidebar.zig").sessionTitle(chat, c, locale, s.target, false);
        if (s.menu and (!c.hasNode(s.anchor) or session.deleted)) s.menu = false;
        const h: f32 = @max(26, c.text.lineHeight(c.theme.textStyle(.{})) + 8);
        const size: ui.Size = .{ .w = 218, .h = 5 * h + 2 * c.theme.controls.gap + 10 };
        if (ui.contextMenu(c, "chat-history-menu", &s.menu, s.anchor, s.position, size)) |popup| {
            defer popup.end();
            popup.setName(tr(locale, "Conversation actions", "对话操作"));
            _ = popup.panel.gap(2).scrollY();
            if (item(c, tr(locale, "Rename", "重命名"), h, false)) {
                popup.dismiss();
                s.rename = .init(chat.allocator);
                s.rename.?.setText(title) catch {
                    s.notice = .rename_failed;
                    s.deinit();
                    return false;
                };
                s.dialog = true;
                return false;
            }
            if (item(c, if (session.pinned) tr(locale, "Unpin", "取消置顶") else tr(locale, "Pin", "置顶"), h, false)) {
                popup.dismiss();
                chat.sessionAtMut(s.target).pinned = !session.pinned;
            }
            ui.divider(c);
            if (item(c, tr(locale, "Fork Chat", "分叉对话"), h, session.transcript.transcript().len == 0)) {
                popup.dismiss();
                chat.fork(s.target) catch {
                    s.notice = .fork_failed;
                    return false;
                };
                return true;
            }
            if (session.native_id) |id| {
                if (item(c, tr(locale, "Copy Agent Session ID", "复制智能体会话 ID"), h, false)) {
                    popup.dismiss();
                    if (c.clipboard == null or !c.clipboard.?.write(id)) s.notice = .copy_failed;
                }
            }
            ui.divider(c);
            const busy = if (chat.running) |run| run.session == s.target else false;
            if (item(c, tr(locale, "Delete…", "删除…"), h, busy)) {
                popup.dismiss();
                s.dialog = true;
            }
            if (s.menu and c.focus == 0) c.setFocus(c.preferredFocusWithin(popup.panel.id()) orelse 0);
            return false;
        }
        const renaming = s.rename != null;
        const popup = ui.dialog(c, "chat-history-dialog", &s.dialog, .{ .w = 420, .h = 146 }) orelse {
            s.deinit();
            return false;
        };
        defer popup.end();
        const caption = if (renaming) tr(locale, "Rename Conversation", "重命名对话") else tr(locale, "Delete Conversation?", "删除对话？");
        popup.setName(caption);
        ui.text(c, caption, .{ .weight = .semibold });
        const submit = if (s.rename) |*buffer| blk: {
            const field = ui.textField(c, tr(locale, "Conversation title", "对话标题"), buffer, .{});
            if (c.focus == 0) _ = ui.selectTextField(c, field, buffer, .all);
            break :blk field.submitted;
        } else blk: {
            ui.text(c, title, .{ .truncate = true });
            ui.text(c, tr(locale, "The local history and draft will be removed.", "将删除本地对话记录和草稿。"), .{ .wrap = true, .color = c.theme.muted });
            break :blk false;
        };
        const row_box = ui.div(c).row().wFull().gap(8);
        defer row_box.end();
        ui.spacer(c);
        const cancel = ui.button(c, tr(locale, "Cancel", "取消"), .{});
        if (!renaming and c.focus == 0) c.setFocus(c.preferredFocusWithin(row_box.id()) orelse 0);
        const confirm = ui.button(c, if (renaming) tr(locale, "Save", "保存") else tr(locale, "Delete Conversation", "删除对话"), .{ .variant = .primary });
        if (cancel.clicked) popup.dismiss() else if (confirm.clicked or submit) {
            popup.dismiss();
            if (s.rename) |*buffer| {
                const clean = std.mem.trim(u8, buffer.text(), " \t\r\n");
                const line = std.mem.sliceTo(clean, '\n');
                var end = @min(line.len, 256);
                while (end < line.len and line[end] & 0xc0 == 0x80) end -= 1;
                const name = if (end == 0) null else chat.allocator.dupe(u8, line[0..end]) catch {
                    s.notice = .rename_failed;
                    return false;
                };
                const edit = chat.sessionAtMut(s.target);
                if (edit.title_override) |old| chat.allocator.free(old);
                edit.title_override = name;
            } else if (chat.running == null or chat.running.?.session != s.target) s.delete_request = s.target;
        }
        return false;
    }
};

fn item(c: *ui.Context, label: []const u8, h: f32, disabled: bool) bool {
    const row_box = ui.div(c).wFull().h(h).shrink(0);
    defer row_box.end();
    return ui.button(c, label, .{ .variant = .ghost, .truncate = true, .disabled = disabled }).clicked;
}
