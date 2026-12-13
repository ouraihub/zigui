//! Git snapshot comparison. Writes are explicit, reviewed intents consumed by the host.
const std = @import("std");
const ui = @import("zigui_ui");
const Locale = @import("autocode_i18n").Locale;
const E = @import("autocode_settings_contract").editor;
const project = @import("autocode_project_contract");
const Change = project.GitChange;
const git_panel = @import("git_panel.zig");
const Selection = git_panel.Selection;
const tr = @import("../settings/settings_content.zig").localized;
const Actions = @import("git_actions.zig").State;
const Hunk = project.GitHunk;
const Snapshot = project.GitPanelResult.Snapshot;

pub const State = struct {
    open: bool = false,
    project_view: bool = false,
    staged: bool = false,
    expand_untracked: bool = false,
    path: [4096]u8 = undefined,
    reveal_file: bool = true,
    len: usize = 0,
    full_file: ?bool = null,
    restore_review: ?Hunk = null,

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
        self.full_file = null;
        self.restore_review = null;
    }

    pub fn draw(self: *State, c: *ui.Context, locale: Locale, prefs: *const E.Settings, state: ?*const project.GitPanelResult, actions: *Actions, trusted: bool) void {
        if (prefs.flag(.git_disable_git, null) or !prefs.flag(.git_enable_diff, null) or !prefs.flag(.git_enable_status, null)) self.open = false;
        if (!self.open) return;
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
        const snapshot = if (state) |result| switch (result.*) {
            .ready => &result.ready,
            else => return ui.text(c, tr(locale, "Git changes are unavailable.", "无法读取 Git 更改。"), .{ .wrap = true }),
        } else return ui.text(c, tr(locale, "Refreshing Git changes…", "正在刷新 Git 更改…"), .{ .wrap = true });
        const notice_h = if (actions.notice != .done) actions.drawNotice(c, locale, row_h) else 0;
        const body_h = @max(0, height - row_h - 3 * m.gap - notice_h);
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
                self.drawFile(c, locale, prefs, snapshot, item, row_h, body_h, path_style, actions, trusted);
                return;
            }
        }
        ui.text(c, tr(locale, "This file no longer appears in the Git changes.", "此文件已不在 Git 更改列表中。"), .{ .wrap = true });
    }

    fn drawFile(self: *State, c: *ui.Context, locale: Locale, prefs: *const E.Settings, snapshot: *const Snapshot, item: Change, row_h: f32, height: f32, path_style: E.version_control.PathStyle, actions: *Actions, trusted: bool) void {
        const m = c.theme.controls;
        const path = c.alloc().dupe(u8, item.path) catch @panic("Git diff path");
        if (self.full_file == null) self.full_file = prefs.flag(.git_file_diff_show_full_file, null);
        const switcher = ui.div(c).row().wFull().h(row_h).shrink(0).itemsCenter().gap(m.inset);
        const name = ui.div(c).w(0).grow(1).clip();
        ui.text(c, git_panel.pathLabel(c.alloc(), path, path_style), .{ .weight = .semibold, .truncate = true });
        name.end();
        const was_staged = self.staged;
        if (snapshot.comparison == .default_branch) {
            ui.text(c, tr(locale, "Default Branch · Read-only", "默认分支 · 只读"), .{ .truncate = true, .color = c.theme.muted });
            self.staged = false;
        } else if (item.staged != null and item.worktree != null) {
            if (ui.button(c, tr(locale, "Staged", "已暂存"), .{ .key = "diff-staged", .variant = if (self.staged) .primary else .ghost }).clicked) self.staged = true;
            if (ui.button(c, tr(locale, "Working Tree", "工作树"), .{ .key = "diff-working", .variant = if (self.staged) .ghost else .primary }).clicked) self.staged = false;
        } else self.staged = item.worktree == null;
        if (self.staged != was_staged) self.restore_review = null;
        if (ui.button(c, if (self.full_file.?) tr(locale, "Changes Only", "仅显示更改") else tr(locale, "Full File", "显示完整文件"), .{ .key = "git-diff-full-file", .variant = .ghost, .truncate = true }).clicked) self.full_file = !self.full_file.?;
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
        var hunk_ui: HunkUi = .{
            .actions = actions,
            .locale = locale,
            .snapshot = snapshot,
            .item = item,
            .diff = diff,
            .staged = self.staged,
            .review = &self.restore_review,
        };
        const controls = trusted and snapshot.comparison == .head and !snapshot.limited and snapshot.head_digest != null and prefs.flag(.git_show_stage_restore_buttons, null);
        c.keyInt(std.hash.Wyhash.hash(@intFromBool(self.staged), path));
        const box = ui.div(c).wFull().clip();
        defer box.end();
        const header_rows: f32 = if (collapsible) 2 else 1;
        const diff_height = @max(0, height - header_rows * (row_h + m.gap));
        @import("../editor/editor_diff.zig").drawGit(c, diff.before, diff.after, prefs, diff_height, !self.full_file.?, if (controls) .{ .context = &hunk_ui, .draw = HunkUi.draw } else null);
    }
};

const HunkUi = struct {
    actions: *Actions,
    locale: Locale,
    snapshot: *const Snapshot,
    item: Change,
    diff: Change.Diff,
    staged: bool,
    review: *?Hunk,

    fn draw(ptr: *anyopaque, c: *ui.Context, span: Hunk) void {
        const self: *HunkUi = @ptrCast(@alignCast(ptr));
        const locale = self.locale;
        ui.spacer(c);
        if (self.review.* != null and std.meta.eql(self.review.*.?, span)) {
            if (ui.button(c, tr(locale, "Confirm Restore", "确认还原"), .{ .key = "confirm-restore-hunk", .height = 24, .variant = .primary }).clicked) self.queue(.restore, span);
            if (ui.button(c, tr(locale, "Cancel", "取消"), .{ .key = "cancel-restore-hunk", .height = 24, .variant = .ghost }).clicked) self.review.* = null;
            return;
        }
        if (ui.button(c, if (self.staged) tr(locale, "Unstage Hunk", "取消暂存差异块") else tr(locale, "Stage Hunk", "暂存差异块"), .{ .key = "stage-hunk", .height = 24, .variant = .ghost }).clicked) self.queue(if (self.staged) .unstage else .stage, span);
        if (!self.staged and self.item.openable and self.item.worktree == .modified and self.item.staged != .deleted) {
            if (ui.button(c, tr(locale, "Restore Hunk", "还原差异块"), .{ .key = "restore-hunk", .height = 24, .variant = .ghost }).clicked) self.review.* = span;
        }
    }

    fn queue(self: *HunkUi, kind: Hunk.Kind, span: Hunk) void {
        self.review.* = null;
        self.actions.request = .{ .hunk = .{
            .path = self.item.path,
            .kind = kind,
            .span = span,
            .diff = self.diff,
            .work_exists = if (self.staged) null else self.item.worktree != .deleted,
            .index_digest = self.snapshot.index_digest,
            .head_oid = self.snapshot.head_oid,
            .head_digest = self.snapshot.head_digest.?,
        } };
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
        actions: Actions = .{},

        fn draw(self: *@This(), c: *ui.Context) void {
            self.state.draw(c, .en, &self.prefs, &self.snapshot, &self.actions, true);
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
    fixture.prefs.global[@backingInt(E.Id.diff_view_style)] = .{ .choice = @backingInt(@import("../editor/editor_diff.zig").Style.unified) };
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
    try tester.click("Changes Only");
    tester.frame(view);
    try tester.expectText(path);
    try t.expect(!tester.has("prefix") and !tester.has("gap") and !tester.has("suffix"));
    for ([_][]const u8{ "before A", "after A", "before B", "after B" }) |line| try tester.expectText(line);
    try tester.click("Staged");
    try tester.expectText("head");
    try tester.expectText("index");
    try t.expect(!tester.has("after A"));

    fixture.prefs.global[@backingInt(E.Id.diff_view_style)] = .{ .choice = @backingInt(@import("../editor/editor_diff.zig").Style.split) };
    fixture.prefs.global[@backingInt(E.Id.minimum_split_diff_width)] = .{ .number = 0 };
    try tester.click("Working Tree");
    try t.expect(!tester.has("gap"));
    try t.expect((try tester.find("before A")).x < (try tester.find("after A")).x);
    try tester.expectText("after B");

    fixture.snapshot.ready.head_digest = @splat(1);
    tester.frame(view);
    var clicked = false;
    for (tester.ctx.nodes.items) |node| {
        if (node.interactive and std.mem.eql(u8, node.name orelse "", "Stage Hunk")) {
            tester.clickAt(node.rect.center());
            clicked = true;
            break;
        }
    }
    try t.expect(clicked);
    const request = fixture.actions.request.?.hunk;
    try t.expectEqual(Hunk.Kind.stage, request.kind);
    try t.expectEqualStrings("before A\n", request.diff.before[request.span.old_range.start..request.span.old_range.end]);
    try t.expectEqualStrings("after A\n", request.diff.after[request.span.new_range.start..request.span.new_range.end]);
    fixture.prefs.global[@backingInt(E.Id.git_show_stage_restore_buttons)] = .{ .flag = false };
    tester.frame(view);
    for (tester.ctx.nodes.items) |node| {
        const name = node.name orelse continue;
        try t.expect(!std.mem.eql(u8, name, "Stage Hunk") and !std.mem.eql(u8, name, "Unstage Hunk"));
    }
    fixture.state.show(.{ .path = path, .action = .file_diff, .staged = false });
    tester.frame(view);
    try t.expect(tester.has("Full File") and !tester.has("gap"));
    fixture.prefs.global[@backingInt(E.Id.git_show_stage_restore_buttons)] = .{ .flag = true };
    fixture.snapshot.ready.comparison = .default_branch;
    tester.frame(view);
    try tester.expectText("Default Branch · Read-only");
    try t.expect(!tester.has("Stage Hunk"));
}
