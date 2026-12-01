//! Read-only comparisons over the current Git worker snapshot; never opens or mutates a draft.
const std = @import("std");
const ui = @import("zigui_ui");
const Locale = @import("autocode_i18n").Locale;
const E = @import("autocode_settings_contract").editor;
const project = @import("autocode_project_contract");
const Change = project.GitChange;
const git_panel = @import("git_panel.zig");
const Selection = git_panel.Selection;
const tr = @import("settings_content.zig").localized;

pub const State = struct {
    open: bool = false,
    project_view: bool = false,
    staged: bool = false,
    expand_untracked: bool = false,
    path: [4096]u8 = undefined,
    reveal_file: bool = true,
    len: usize = 0,

    pub fn show(self: *State, selection: Selection) void {
        if (selection.path.len > self.path.len) return;
        self.select(selection.path, selection.staged);
        self.project_view = selection.action == .project_diff;
        self.open = true;
        self.reveal_file = true;
    }

    fn select(self: *State, path: []const u8, staged: bool) void {
        @memcpy(self.path[0..path.len], path);
        self.len = path.len;
        self.staged = staged;
        self.expand_untracked = false;
    }

    pub fn draw(self: *State, c: *ui.Context, locale: Locale, prefs: *const E.Settings, state: ?*const project.GitPanelResult) void {
        const live = state != null and state.?.* == .ready;
        if (!live) self.open = false;
        const m = c.theme.controls;
        const width = @min(c.size.w, if (self.project_view) @as(f32, 1000) else 820);
        const height = c.size.h * 0.84;
        const dialog = ui.dialog(c, "git-difference", &self.open, .{ .w = width, .h = height }) orelse return;
        defer dialog.end();
        const title = if (self.project_view) tr(locale, "Project Diff", "项目差异") else tr(locale, "File Diff", "文件差异");
        dialog.setName(title);
        const row_h = @max(c.text.lineHeight(.{ .size = c.theme.font_size }), m.icon_size) + 2 * m.inset;
        {
            const header = ui.div(c).row().wFull().h(row_h).shrink(0).itemsCenter().gap(m.inset);
            defer header.end();
            const name = ui.div(c).w(0).grow(1).clip();
            ui.text(c, title, .{ .weight = .semibold });
            name.end();
            if (ui.iconButton(c, "close-git-diff", tr(locale, "Close Diff", "关闭差异"), .close, .{ .size = row_h }).clicked) dialog.dismiss();
        }
        const snapshot = &state.?.ready;
        const body_h = @max(0, height - row_h - 3 * m.gap);
        const path_style = prefs.choice(E.version_control.PathStyle, .git_path_style, null);
        const body = ui.div(c).row().wFull().h(body_h).gap(m.gap).clip();
        defer body.end();
        if (self.project_view) {
            const sidebar = ui.div(c).w(@min(260, width * 0.31)).hFull().shrink(0).clip();
            defer sidebar.end();
            const reveal = if (self.reveal_file) fileIndex(snapshot.changes, self.path[0..self.len]) else null;
            self.reveal_file = false;
            const list = ui.virtualListReveal(c, "git-diff-files", snapshot.changes.len, row_h, body_h, reveal);
            defer list.end();
            for (snapshot.changes[list.first..list.stop]) |item| {
                const path = c.alloc().dupe(u8, item.path) catch @panic("Git diff path");
                c.key(path);
                const row = ui.div(c).wFull().h(row_h).shrink(0).px(m.inset).justifyCenter().clip();
                defer row.end();
                const selected = std.mem.eql(u8, self.path[0..self.len], item.path);
                c.node(row.index).semantic = .{ .button = .{ .selected = selected } };
                const click = row.interact(.{ .name = path });
                if (selected or click.hovered) _ = row.bg(if (selected) c.theme.surface_pressed else c.theme.surface_hover);
                if (c.focus == click.id) _ = row.border(c.theme.focus, m.stroke);
                ui.text(c, git_panel.pathLabel(c.alloc(), path, path_style), .{ .truncate = true });
                if (click.clicked) self.select(item.path, item.worktree == null);
            }
        }
        const content = ui.div(c).w(0).grow(1).hFull().gap(m.gap).clip();
        defer content.end();
        for (snapshot.changes) |item| {
            if (std.mem.eql(u8, item.path, self.path[0..self.len])) {
                self.drawFile(c, locale, prefs, item, row_h, body_h, path_style);
                return;
            }
        }
        ui.text(c, tr(locale, "This file no longer appears in the Git changes.", "此文件已不在 Git 更改列表中。"), .{ .wrap = true });
    }

    fn drawFile(self: *State, c: *ui.Context, locale: Locale, prefs: *const E.Settings, item: Change, row_h: f32, height: f32, path_style: E.version_control.PathStyle) void {
        const m = c.theme.controls;
        const path = c.alloc().dupe(u8, item.path) catch @panic("Git diff path");
        const switcher = ui.div(c).row().wFull().h(row_h).shrink(0).itemsCenter().gap(m.inset);
        const name = ui.div(c).w(0).grow(1).clip();
        ui.text(c, git_panel.pathLabel(c.alloc(), path, path_style), .{ .weight = .semibold, .truncate = true });
        name.end();
        if (item.staged != null and item.worktree != null) {
            if (ui.button(c, tr(locale, "Staged", "已暂存"), .{ .key = "diff-staged", .variant = if (self.staged) .primary else .ghost }).clicked) self.staged = true;
            if (ui.button(c, tr(locale, "Working Tree", "工作树"), .{ .key = "diff-working", .variant = if (self.staged) .ghost else .primary }).clicked) self.staged = false;
        } else self.staged = item.worktree == null;
        switcher.end();
        if (item.staged == .conflict) return ui.text(c, tr(locale, "Conflict: resolve it in your Git client.", "此文件有冲突，请在 Git 客户端中解决。"), .{ .wrap = true });
        const collapsible = !self.staged and item.worktree == .untracked and prefs.flag(.git_panel_collapse_untracked_diff, null);
        if (collapsible) {
            const label = if (self.expand_untracked) tr(locale, "Collapse Untracked Diff", "折叠未跟踪的差异") else tr(locale, "Expand Untracked Diff", "展开未跟踪的差异");
            if (ui.button(c, label, .{ .key = "diff-untracked", .variant = .ghost }).clicked) self.expand_untracked = !self.expand_untracked;
            if (!self.expand_untracked) return;
        }
        const diff = (if (self.staged) item.staged_diff else item.worktree_diff) orelse
            return ui.text(c, tr(locale, "Text diff unavailable for this file (format or size limit).", "此文件无法显示文本差异（格式或大小受限）。"), .{ .wrap = true });
        const count = if (diff.before.len == 0) 0 else 1 + std.mem.count(u8, diff.before, "\n");
        const old = c.alloc().alloc([]const u8, count) catch @panic("Git diff lines");
        var lines = std.mem.splitScalar(u8, diff.before, '\n');
        for (old) |*line| line.* = lines.next().?;
        c.keyInt(std.hash.Wyhash.hash(@intFromBool(self.staged), path));
        const box = ui.div(c).wFull().clip();
        defer box.end();
        const controls: f32 = if (collapsible) 2 else 1;
        const diff_height = @max(0, height - controls * (row_h + m.gap));
        const renderer = @import("editor_diff.zig");
        if (prefs.flag(.git_file_diff_show_full_file, null)) {
            renderer.draw(c, old, diff.after, prefs, null, diff_height, c.theme.font_size);
        } else {
            renderer.drawChanges(c, old, diff.after, prefs, diff_height, c.theme.font_size);
        }
    }
};

fn fileIndex(rows: []const Change, path: []const u8) ?usize {
    for (rows, 0..) |row, i| if (std.mem.eql(u8, row.path, path)) return i;
    return null;
}

test "Git file diff full-file preference keeps changes and hides unchanged gaps" {
    const t = std.testing;
    const Fixture = struct {
        state: State = .{},
        prefs: E.Settings = .{},
        snapshot: project.GitPanelResult,

        fn draw(self: *@This(), c: *ui.Context) void {
            self.state.draw(c, .en, &self.prefs, &self.snapshot);
        }
    };
    const path = "src/code.zig";
    var fixture: Fixture = .{ .snapshot = .{ .ready = .{ .arena = .init(t.allocator), .changes = &.{.{
        .path = path,
        .staged = .modified,
        .worktree = .modified,
        .staged_diff = .{ .before = "head", .after = "index" },
        .worktree_diff = .{ .before = "prefix\nbefore A\ngap\nbefore B\nsuffix", .after = "prefix\nafter A\ngap\nafter B\nsuffix" },
    }} } } };
    defer fixture.snapshot.deinit();
    fixture.prefs.global[@backingInt(E.Id.word_diff_enabled)] = .{ .flag = false };
    fixture.prefs.global[@backingInt(E.Id.diff_view_style)] = .{ .choice = @backingInt(@import("editor_diff.zig").Style.unified) };
    fixture.state.show(.{ .path = path, .action = .file_diff, .staged = false });
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 850, .h = 580 } });
    defer tester.deinit();
    const view = ui.View.init(&fixture, Fixture.draw);
    tester.frame(view);
    try tester.expectText("code.zig — src");
    try tester.expectText("prefix");
    try tester.expectText("gap");
    try tester.expectText("suffix");

    fixture.prefs.global[@backingInt(E.Id.git_file_diff_show_full_file)] = .{ .flag = false };
    fixture.prefs.global[@backingInt(E.Id.git_path_style)] = .{ .choice = @backingInt(E.version_control.PathStyle.file_path_first) };
    tester.frame(view);
    try tester.expectText(path);
    try t.expect(!tester.has("prefix") and !tester.has("gap") and !tester.has("suffix"));
    for ([_][]const u8{ "before A", "after A", "before B", "after B" }) |line| try tester.expectText(line);
    try tester.click("Staged");
    try tester.expectText("head");
    try tester.expectText("index");
    try t.expect(!tester.has("after A"));

    fixture.prefs.global[@backingInt(E.Id.diff_view_style)] = .{ .choice = @backingInt(@import("editor_diff.zig").Style.split) };
    fixture.prefs.global[@backingInt(E.Id.minimum_split_diff_width)] = .{ .number = 0 };
    try tester.click("Working Tree");
    try t.expect(!tester.has("gap"));
    try t.expect((try tester.find("before A")).x < (try tester.find("after A")).x);
    try tester.expectText("after B");
}
