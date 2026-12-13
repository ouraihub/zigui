//! Title-bar popover for opening registered local worktrees.
const std = @import("std");
const ui = @import("zigui_ui");
const Locale = @import("autocode_i18n").Locale;
const Entry = @import("autocode_project_contract").GitWorktree;
const tr = @import("../settings/settings_content.zig").localized;

pub const Picker = struct {
    open: bool = false,
    anchor: ui.Id = 0,
    load: bool = false,
    failed: bool = false,
    entries: []const Entry = &.{},
    current: usize = 0,
    picked: ?[]const u8 = null,

    pub fn draw(self: *Picker, c: *ui.Context, locale: Locale) void {
        const rect = c.rectOf(self.anchor) orelse {
            self.open = false;
            return;
        };
        const m = c.theme.controls;
        const row_h = @max(26, c.text.lineHeight(c.theme.textStyle(.{})) + 2 * m.inset);
        const height = @min(@min(300, @max(0, c.size.h - rect.y - rect.h)), 2 * m.gap + row_h * @as(f32, @floatFromInt(@max(@as(usize, 1), self.entries.len))));
        const popup = ui.contextMenu(c, "title-worktrees", &self.open, self.anchor, .{ .x = rect.x, .y = rect.y + rect.h }, .{ .w = 380, .h = height }) orelse return;
        defer popup.end();
        popup.setName(tr(locale, "Local Worktrees", "本地工作树"));
        if (self.entries.len == 0) {
            ui.text(c, if (self.failed) tr(locale, "Could not read local worktrees.", "无法读取本地工作树。") else tr(locale, "Reading local worktrees…", "正在读取本地工作树…"), .{ .color = c.theme.muted, .truncate = true });
            return;
        }
        const area = ui.scrollArea(c, "worktree-list", @max(0, height - 2 * m.gap));
        defer area.end();
        var move_to: ?ui.Id = null;
        var focused: ?usize = null;
        var ids: [64]ui.Id = undefined;
        const visible_entries = self.entries[0..@min(self.entries.len, ids.len)];
        for (visible_entries, 0..) |entry, index| {
            c.key(entry.path);
            const current = index == self.current;
            const row = ui.div(c).row().wFull().h(row_h).shrink(0).px(m.inset).gap(m.gap).itemsCenter().rounded(c.theme.radius).clip();
            defer row.end();
            const hit = row.interact(.{ .name = frameText(c, entry.path) });
            ids[index] = hit.id;
            if (hit.focused) focused = index;
            if (current) move_to = hit.id;
            c.node(row.index).semantic = .{ .button = .{ .selected = current } };
            if (hit.hovered or hit.focused) _ = row.bg(c.theme.surface_hover);
            if (hit.focused) _ = row.border(c.theme.focus, m.stroke);
            const name = ui.div(c).w(0).grow(1).clip();
            ui.text(c, frameText(c, entry.name), .{ .weight = if (current) .semibold else .regular, .truncate = true });
            name.end();
            if (entry.branch) |branch| ui.text(c, frameText(c, branch), .{ .color = c.theme.muted, .truncate = true });
            if (current) ui.iconColor(c, .check, null, c.theme.muted);
            if (hit.clicked) {
                if (!current) self.picked = entry.path;
                popup.dismiss();
                break;
            }
        }
        if (!self.open) return;
        if (c.focus == 0) c.setFocus(move_to orelse 0);
        if (focused) |index| {
            const last = visible_entries.len - 1;
            const next = if (c.input.keyPressed(.up, .{})) index -| 1 else if (c.input.keyPressed(.down, .{})) @min(index + 1, last) else return;
            c.setFocus(ids[next]);
            _ = c.revealScrollChild(area.viewport.id(), ids[next]);
        }
    }
};

fn frameText(c: *ui.Context, text: []const u8) []const u8 {
    return c.alloc().dupe(u8, text) catch @panic("worktree label allocation");
}
