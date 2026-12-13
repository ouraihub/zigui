//! Read-only view of one file a commit changed, against the commit's first parent.
const std = @import("std");
const ui = @import("zigui_ui");
const Locale = @import("autocode_i18n").Locale;
const E = @import("autocode_settings_contract").editor;
const project = @import("autocode_project_contract");
const tr = @import("../settings/settings_content.zig").localized;
const git_panel = @import("git_panel.zig");
const List = @import("git_history_list.zig").State;
const history = @import("git_history.zig");

pub fn draw(list: *List, c: *ui.Context, locale: Locale, prefs: *const E.Settings, avatars: ?history.AvatarSource) void {
    const target = list.open orelse return;
    // While the expanded commit reloads, keep the request; close only if the commit collapsed.
    const files = list.loaded() orelse {
        if (list.expanded == null or !std.mem.eql(u8, &list.expanded.?, &target.commit)) list.open = null;
        return;
    };
    if (prefs.flag(.git_disable_git, null) or !prefs.flag(.git_enable_diff, null)) {
        list.open = null;
        return;
    }
    var open = true;
    const m = c.theme.controls;
    const width = @min(c.size.w, if (target.project) @as(f32, 1000) else 820);
    const height = c.size.h * 0.84;
    const dialog = ui.dialog(c, "git-commit-diff", &open, .{ .w = width, .h = height }) orelse {
        list.open = null;
        return;
    };
    defer dialog.end();
    defer if (!open) {
        list.open = null;
    };
    const hex = std.fmt.bytesToHex(files.commit, .lower);
    const title = c.alloc().print("{s} · {s}", .{ tr(locale, "Commit Diff", "提交差异"), hex[0..7] }) catch @panic("Git commit diff title");
    dialog.setName(title);
    const row_h = @max(c.text.lineHeight(.{ .size = c.theme.font_size }), m.icon_size) + 2 * m.inset;
    {
        const header = ui.div(c).row().wFull().h(row_h).shrink(0).itemsCenter().gap(m.inset);
        defer header.end();
        if (avatars != null) history.drawAvatar(c, avatars, files.commit, @min(28, row_h));
        const name = ui.div(c).w(0).grow(1).clip();
        ui.text(c, title, .{ .weight = .semibold, .truncate = true });
        name.end();
        ui.text(c, tr(locale, "Read-only", "只读"), .{ .color = c.theme.muted });
        if (ui.iconButton(c, "close-git-commit-diff", tr(locale, "Close Diff", "关闭差异"), .close, .{ .size = row_h }).clicked) dialog.dismiss();
    }
    const body_h = @max(0, height - row_h - 3 * m.gap);
    const path_style = prefs.choice(E.version_control.PathStyle, .git_path_style, null);
    const body = ui.div(c).row().wFull().h(body_h).gap(m.gap).clip();
    defer body.end();
    if (target.project) {
        const sidebar = ui.div(c).w(@min(260, width * 0.31)).hFull().shrink(0).clip();
        defer sidebar.end();
        const list_view = ui.virtualListReveal(c, "git-commit-diff-files", files.files.len, row_h, body_h, if (target.reveal) target.index else null);
        list.open.?.reveal = false;
        defer list_view.end();
        for (files.files[list_view.first..list_view.stop], list_view.first..) |item, index| {
            const path = c.alloc().dupe(u8, item.path) catch @panic("Git commit diff path");
            c.key(path);
            const row = ui.div(c).wFull().h(row_h).shrink(0).px(m.inset).justifyCenter().clip();
            defer row.end();
            const selected = index == target.index;
            c.node(row.index).semantic = .{ .button = .{ .selected = selected } };
            const click = row.interact(.{ .name = path });
            if (selected or click.hovered) _ = row.bg(if (selected) c.theme.surface_pressed else c.theme.surface_hover);
            if (c.focus == click.id) _ = row.border(c.theme.focus, m.stroke);
            ui.text(c, git_panel.pathLabel(c.alloc(), path, path_style), .{ .truncate = true });
            if (click.clicked) list.open.?.index = index;
        }
    }
    const content = ui.div(c).w(0).grow(1).hFull().gap(m.gap).clip();
    defer content.end();
    const item = list.file() orelse return;
    const path = c.alloc().dupe(u8, item.path) catch @panic("Git commit diff path");
    {
        const switcher = ui.div(c).row().wFull().h(row_h).shrink(0).itemsCenter().gap(m.inset);
        defer switcher.end();
        const name = ui.div(c).w(0).grow(1).clip();
        ui.text(c, git_panel.pathLabel(c.alloc(), path, path_style), .{ .weight = .semibold, .truncate = true });
        name.end();
        const full = list.open.?.full_file;
        if (ui.button(c, if (full) tr(locale, "Changes Only", "仅显示更改") else tr(locale, "Full File", "显示完整文件"), .{ .key = "git-commit-diff-full-file", .variant = .ghost, .truncate = true }).clicked) list.open.?.full_file = !full;
    }
    const diff = item.diff orelse
        return ui.text(c, tr(locale, "Text diff unavailable for this file (format or size limit).", "此文件无法显示文本差异（格式或大小受限）。"), .{ .wrap = true });
    c.keyInt(std.hash.Wyhash.hash(0, path));
    @import("../editor/editor_diff.zig").drawGit(c, diff.before, diff.after, prefs, @max(0, body_h - row_h - m.gap), !list.open.?.full_file, null);
}

test "Git commit diff shows one file read-only and switches files in project view" {
    const t = std.testing;
    const Fixture = struct {
        list: List = .{},
        prefs: E.Settings = .{},

        fn draw(self: *@This(), c: *ui.Context) void {
            @import("git_commit_diff.zig").draw(&self.list, c, .en, &self.prefs, null);
        }
    };
    const commit: project.GitOid = @splat(7);
    var fixture: Fixture = .{};
    fixture.list.expanded = commit;
    fixture.list.files = .{ .arena = .init(t.allocator), .commit = commit, .files = &.{
        .{ .path = "a.txt", .status = .modified, .diff = .{ .before = "keep\nold a\n", .after = "keep\nnew a\n" } },
        .{ .path = "img.png", .status = .added },
    } };
    defer fixture.list.deinit();
    fixture.prefs.global[@backingInt(E.Id.word_diff_enabled)] = .{ .flag = false };
    fixture.prefs.global[@backingInt(E.Id.diff_view_style)] = .{ .choice = @backingInt(@import("../editor/editor_diff.zig").Style.unified) };
    fixture.list.open = .{ .commit = commit, .index = 0, .project = true };
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 1100, .h = 700 } });
    defer tester.deinit();
    const view = ui.View.init(&fixture, Fixture.draw);
    tester.frame(view);
    try tester.expectText("Read-only");
    try tester.expectText("old a");
    try tester.expectText("new a");
    try t.expect(!tester.has("Stage Hunk") and !tester.has("Restore Hunk"));
    try tester.click("img.png");
    tester.frame(view);
    try tester.expectText("Text diff unavailable for this file (format or size limit).");
    try tester.click("Close Diff");
    tester.frame(view);
    try t.expectEqual(@as(?List.File, null), fixture.list.open);
}
