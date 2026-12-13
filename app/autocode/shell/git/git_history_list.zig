//! The Git dock's history list. A commit row expands in place to the files it changed.
const std = @import("std");
const ui = @import("zigui_ui");
const E = @import("autocode_settings_contract").editor;
const Locale = @import("autocode_i18n").Locale;
const project = @import("autocode_project_contract");
const History = project.GitHistory;
const Files = project.GitCommitFiles;
const Oid = project.GitOid;
const tr = @import("../settings/settings_content.zig").localized;
const date = @import("git_history_date.zig");
const git_panel = @import("git_panel.zig");
const view = @import("git_history.zig");

/// Rust waits this long before showing "Loading…", so fast reads don't flash.
pub const loading_delay_ms = 150;

/// One expanded commit. Only the most recent expansion is kept, as a loaded snapshot or a pending request.
pub const State = struct {
    expanded: ?Oid = null,
    since_ms: u64 = 0,
    /// Owned by the shell; loaded for `expanded` when its commit matches.
    files: ?Files = null,
    /// A file to show in the read-only commit diff.
    open: ?File = null,

    pub const File = struct { commit: Oid, index: usize, project: bool = false, full_file: bool = false, reveal: bool = true };

    pub fn deinit(self: *State) void {
        if (self.files) |*files| files.deinit();
        self.* = .{};
    }

    /// The commit whose files the host should load, if not loaded yet.
    pub fn wanted(self: *const State) ?Oid {
        const commit = self.expanded orelse return null;
        if (self.loaded()) |_| return null;
        return commit;
    }

    pub fn loaded(self: *const State) ?*const Files {
        const files = if (self.files) |*value| value else return null;
        return if (self.expanded != null and std.mem.eql(u8, &files.commit, &self.expanded.?)) files else null;
    }

    pub fn file(self: *const State) ?*const Files.File {
        const target = self.open orelse return null;
        const files = self.loaded() orelse return null;
        if (!std.mem.eql(u8, &files.commit, &target.commit) or target.index >= files.files.len) return null;
        return &files.files[target.index];
    }

    fn toggle(self: *State, commit: Oid, now: u64) void {
        if (self.expanded != null and std.mem.eql(u8, &self.expanded.?, &commit)) {
            self.expanded = null;
            return;
        }
        self.expanded = commit;
        self.since_ms = now;
    }
};

const Row = union(enum) { commit: *const History.Commit, file: usize, status: []const u8 };

/// Draws the current HEAD's ancestry. Returns true when the selection changed.
pub fn draw(state: *State, c: *ui.Context, locale: Locale, prefs: *const E.Settings, history: ?*const History, avatars: ?view.AvatarSource, now: i64, height: f32) void {
    const data = history orelse return note(c, tr(locale, "Reading local history…", "正在读取本地历史…"));
    const m = c.theme.controls;
    const line = c.text.lineHeight(.{ .size = c.theme.font_size });
    const commit_h = 2 * line + 2 * m.inset;
    const file_h = line + m.inset;
    const available = view.availableHeight(c, locale, data.status, line, height) orelse return;
    const commits = view.headHistory(c.alloc(), data) catch @panic("Git history list");
    const plan = if (data.remote_plan) |*value| value else null;
    const ahead = if (plan != null and plan.?.tracking == .tracked) plan.?.tracking.tracked.ahead else &.{};
    if (commits.len == 0) {
        const empty = ui.div(c).wFull().h(available).center().clip();
        defer empty.end();
        return note(c, if (data.head == null) tr(locale, "No commits yet", "还没有提交") else tr(locale, "Current HEAD is not available locally", "本地无法读取当前 HEAD"));
    }
    if (state.expanded) |oid| if (!contains(commits, oid)) {
        state.expanded = null;
    };
    const rows = buildRows(state, c, locale, commits) catch @panic("Git history rows");
    // Rows differ in height, so scroll positions are computed from a prefix sum.
    var total: f32 = 0;
    for (rows) |row| total += if (row == .commit) commit_h else file_h;
    const area = ui.scrollArea(c, "git-dock-history", available);
    c.node(area.viewport.index).semantic = .list;
    const offset = ui.scrollOffset(c, area);
    var y: f32 = 0;
    var first: usize = 0;
    while (first < rows.len) : (first += 1) {
        const h: f32 = if (rows[first] == .commit) commit_h else file_h;
        if (y + h > offset) break;
        y += h;
    }
    if (y > 0) ui.div(c).h(y).end();
    var bottom = y;
    var i = first;
    while (i < rows.len and bottom < offset + area.height + commit_h) : (i += 1) {
        switch (rows[i]) {
            .commit => |commit| drawCommit(state, c, locale, commit, avatars, now, commit_h, for (ahead) |oid| {
                if (std.mem.eql(u8, &oid, &commit.oid)) break true;
            } else false),
            .file => |index| drawFile(state, c, locale, prefs, index, file_h),
            .status => |text| {
                const row = indented(c, file_h);
                defer row.end();
                note(c, text);
            },
        }
        bottom += if (rows[i] == .commit) commit_h else file_h;
    }
    if (total > bottom) ui.div(c).h(total - bottom).end();
    area.end();
}

fn buildRows(state: *State, c: *ui.Context, locale: Locale, commits: []const *const History.Commit) ![]const Row {
    var rows: std.ArrayList(Row) = .empty;
    try rows.ensureTotalCapacity(c.alloc(), commits.len + 1);
    for (commits) |commit| {
        rows.appendAssumeCapacity(.{ .commit = commit });
        if (state.expanded == null or !std.mem.eql(u8, &state.expanded.?, &commit.oid)) continue;
        if (state.loaded()) |files| {
            if (files.status != .ready and files.status != .partial) {
                try rows.append(c.alloc(), .{ .status = tr(locale, "Couldn't load the changed files", "无法加载已更改的文件") });
            } else if (files.files.len == 0) {
                try rows.append(c.alloc(), .{ .status = tr(locale, "No changed files", "没有已更改的文件") });
            } else {
                for (0..files.files.len) |index| try rows.append(c.alloc(), .{ .file = index });
                if (files.limited) try rows.append(c.alloc(), .{ .status = tr(locale, "More changed files are not listed (size limit).", "还有更多已更改的文件未列出（大小限制）。") });
            }
        } else if (c.time_ms >= state.since_ms + loading_delay_ms) {
            try rows.append(c.alloc(), .{ .status = tr(locale, "Loading…", "正在加载…") });
        } else {
            const wait: u32 = @intCast(state.since_ms + loading_delay_ms - c.time_ms);
            c.frame_after_ms = @min(c.frame_after_ms orelse wait, wait);
        }
    }
    return rows.items;
}

fn drawCommit(state: *State, c: *ui.Context, locale: Locale, commit: *const History.Commit, avatars: ?view.AvatarSource, now: i64, height: f32, unpushed: bool) void {
    const m = c.theme.controls;
    const key = view.oidLabel(c, commit.oid, false);
    c.key(key);
    const expanded = state.expanded != null and std.mem.eql(u8, &state.expanded.?, &commit.oid);
    const row = ui.div(c).row().wFull().h(height).shrink(0).px(m.inset).gap(m.inset).itemsCenter().clip();
    defer row.end();
    const summary = view.commitSummary(c, locale, commit);
    c.node(row.index).semantic = .{ .button = .{ .selected = expanded } };
    const hit = row.interact(.{ .name = summary, .cursor = .hand });
    if (hit.hovered) _ = row.bg(c.theme.surface_hover);
    if (c.focus == hit.id) _ = row.border(c.theme.focus, m.stroke);
    const keys = c.focus == hit.id and c.keyboard_target == 0;
    const toggle_key = keys and (c.input.keyPressed(.enter, .{}) or c.input.keyPressed(.space, .{}) or
        (c.input.keyPressed(.right, .{}) and !expanded) or (c.input.keyPressed(.left, .{}) and expanded));
    if ((hit.clicked and !c.input.double_click) or toggle_key) {
        state.toggle(commit.oid, c.time_ms);
        c.changed = true;
    }
    ui.icon(c, if (expanded) .chevron_down else .chevron_right, null);
    if (avatars != null) view.drawAvatar(c, avatars, commit.oid, 14);
    {
        const text = ui.div(c).w(0).grow(1).justifyCenter().clip();
        defer text.end();
        ui.text(c, summary, .{ .truncate = true });
        ui.textf(c, .{ .size = c.theme.font_size * 0.83, .color = c.theme.muted, .truncate = true }, "{s}  ·  {s}  ·  {s}", .{
            if (commit.author.len != 0) commit.author else tr(locale, "Unknown author", "未知作者"),
            date.relative(c.alloc(), locale, commit.timestamp, now),
            key[0..7],
        });
    }
    if (unpushed) {
        const label = tr(locale, "Contains Unpushed Changes", "包含未推送的更改");
        const badge = ui.div(c).size(m.icon_size + 4, m.icon_size + 4).shrink(0).center().rounded(c.theme.radius).bg(c.theme.surface).border(c.theme.border, m.stroke);
        ui.icon(c, .arrow_up, label);
        badge.end();
        ui.tooltip(c, hit.id, label);
    }
}

fn drawFile(state: *State, c: *ui.Context, locale: Locale, prefs: *const E.Settings, index: usize, height: f32) void {
    const m = c.theme.controls;
    // A click earlier in this frame may have collapsed the commit these rows belong to.
    const files = state.loaded() orelse return;
    if (index >= files.files.len) return;
    const item = files.files[index];
    const path = c.alloc().dupe(u8, item.path) catch @panic("Git history path");
    c.key(path);
    const row = indented(c, height);
    defer row.end();
    const selected = state.open != null and state.open.?.index == index and std.mem.eql(u8, &state.open.?.commit, &files.commit);
    c.node(row.index).semantic = .{ .button = .{ .selected = selected } };
    const hit = row.interact(.{ .name = path, .cursor = .hand });
    if (selected or hit.hovered) _ = row.bg(if (selected) c.theme.surface_pressed else c.theme.surface_hover);
    if (c.focus == hit.id) _ = row.border(c.theme.focus, m.stroke);
    if (hit.clicked or (c.focus == hit.id and c.keyboard_target == 0 and c.input.keyPressed(.enter, .{}))) {
        // Same mapping as Git changes; "View File" shows the commit's whole file around its changes.
        const action = prefs.choice(E.panels.GitClickBehavior, .git_panel_entry_primary_click_action, null);
        state.open = .{ .commit = files.commit, .index = index, .project = action == .project_diff, .full_file = action == .view_file or prefs.flag(.git_file_diff_show_full_file, null) };
        c.changed = true;
    }
    ui.icon(c, switch (item.status) {
        .added, .untracked => .plus,
        .deleted => .minus,
        .modified, .conflict => .pencil,
    }, switch (item.status) {
        .added, .untracked => tr(locale, "Added", "已添加"),
        .deleted => tr(locale, "Deleted", "已删除"),
        .modified, .conflict => tr(locale, "Modified", "已修改"),
    });
    const name = ui.div(c).w(0).grow(1).clip();
    defer name.end();
    ui.text(c, git_panel.pathLabel(c.alloc(), path, prefs.choice(E.version_control.PathStyle, .git_path_style, null)), .{ .size = c.theme.font_size * 0.92, .truncate = true });
}

fn contains(commits: []const *const History.Commit, oid: Oid) bool {
    for (commits) |commit| if (std.mem.eql(u8, &commit.oid, &oid)) return true;
    return false;
}

/// File rows sit under their commit's summary, past the disclosure icon.
fn indented(c: *ui.Context, height: f32) ui.Div {
    const m = c.theme.controls;
    const row = ui.div(c).row().wFull().h(height).shrink(0).itemsCenter().gap(m.inset).px(m.inset).clip();
    ui.div(c).w(m.icon_size + m.inset).shrink(0).end();
    return row;
}

fn note(c: *ui.Context, text: []const u8) void {
    ui.text(c, text, .{ .color = c.theme.muted, .truncate = true });
}

test "Git history list expands a commit inline, delays loading text, and opens a file" {
    const t = std.testing;
    const Fixture = struct {
        state: State = .{},
        prefs: E.Settings = .{},
        history: History,

        fn draw(self: *@This(), c: *ui.Context) void {
            @import("git_history_list.zig").draw(&self.state, c, .en, &self.prefs, &self.history, null, 604900, 300);
        }
    };
    const head: Oid = @splat(1);
    const base: Oid = @splat(2);
    var fixture: Fixture = .{ .history = .{
        .arena = .init(t.allocator),
        .head = head,
        .remote_plan = .{ .arena = .init(t.allocator), .tracking = .{ .tracked = .{ .ahead = &.{base} } } },
        .commits = &.{
            .{ .oid = @splat(3), .parents = &.{}, .author = "B", .timestamp = 100, .summary = "Other branch" },
            .{ .oid = head, .parents = &.{base}, .author = "Ada", .timestamp = 100, .summary = "Current tip" },
            .{ .oid = base, .parents = &.{}, .author = "Ada", .timestamp = 1, .summary = "Base" },
        },
    } };
    defer fixture.history.deinit();
    defer fixture.state.deinit();
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 390, .h = 320 } });
    defer tester.deinit();
    const view_fn = ui.View.init(&fixture, Fixture.draw);
    tester.frame(view_fn);
    try tester.expectText("Ada  ·  1 week ago  ·  0101010");
    try t.expect(!tester.has("Other branch"));
    const badge = try tester.find("Contains Unpushed Changes");
    try t.expect((try tester.find("Base")).contains(badge.center()));
    try t.expect(!(try tester.find("Current tip")).contains(badge.center()));

    tester.ctx.time_ms = 1000;
    try tester.click("Current tip");
    tester.frame(view_fn);
    try t.expectEqual(@as(?Oid, head), fixture.state.wanted());
    try t.expect(!tester.has("Loading…"));
    tester.ctx.time_ms = 1000 + loading_delay_ms;
    tester.frame(view_fn);
    try tester.expectText("Loading…");

    fixture.state.files = .{ .arena = .init(t.allocator), .commit = head, .files = &.{
        .{ .path = "src/main.zig", .status = .modified },
    } };
    tester.frame(view_fn);
    try t.expectEqual(@as(?Oid, null), fixture.state.wanted());
    try tester.expectText("main.zig — src");
    try t.expect(tester.has("Base"));
    fixture.prefs.global[@backingInt(E.Id.git_panel_entry_primary_click_action)] = .{ .choice = @backingInt(E.panels.GitClickBehavior.file_diff) };
    try tester.click("src/main.zig");
    try t.expect(!fixture.state.open.?.project);
    try t.expectEqualStrings("src/main.zig", fixture.state.file().?.path);

    // A second click on the commit collapses it; files stay cached for the same commit only.
    try tester.click("Current tip");
    tester.frame(view_fn);
    try t.expect(!tester.has("main.zig — src"));
    try t.expectEqual(@as(?Oid, null), fixture.state.wanted());
    try tester.click("Base");
    try t.expectEqual(@as(?Oid, base), fixture.state.wanted());
    try t.expectEqual(@as(?*const Files.File, null), fixture.state.file());
}
