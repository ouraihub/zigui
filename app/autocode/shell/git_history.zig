//! Read-only local Git history. A branch selection reveals its tip, never checks it out.
const std = @import("std");
const ui = @import("zigui_ui");
const E = @import("autocode_settings_contract").editor;
const Locale = @import("autocode_i18n").Locale;
const project = @import("autocode_project_contract");
const History = project.GitHistory;
const Oid = project.GitOid;
const tr = @import("settings_content.zig").localized;
const date = @import("git_history_date.zig");
const Graph = @import("git_history_graph.zig").Graph;
const inline_blame = @import("git_history_inline.zig");

/// Optional, trusted local image provider. It must retain image pixels through presentation.
/// No identity, address, picture, or request is manufactured from commit metadata.
pub const AvatarSource = struct {
    context: *anyopaque,
    lookup: *const fn (*anyopaque, *const History.Commit) ?ui.Image,
};

pub const State = struct {
    pub const View = enum { branches, graph, blame };
    open: bool = false,
    view: View = .graph,
    return_to: ?View = null,
    selected: ?Oid = null,
    reveal: bool = false,

    pub fn show(self: *State, view: View) void {
        self.* = .{ .open = true, .view = view };
    }

    pub fn draw(self: *State, c: *ui.Context, locale: Locale, prefs: *const E.Settings, history: ?*const History, blame: ?*const project.GitBlame, avatars: ?AvatarSource) void {
        if (prefs.flag(.git_disable_git, null)) self.open = false;
        const m = c.theme.controls;
        const width = @min(c.size.w, if (self.view == .branches) @as(f32, 660) else 930);
        const height = c.size.h * 0.83;
        const dialog = ui.dialog(c, "git-history", &self.open, .{ .w = width, .h = height }) orelse return;
        defer dialog.end();
        const title = switch (self.view) {
            .branches => tr(locale, "Local Branches", "本地分支"),
            .graph => tr(locale, "Local Git Graph", "本地 Git 图谱"),
            .blame => tr(locale, "Git Blame", "Git 追溯"),
        };
        dialog.setName(title);
        const row_h = @max(c.text.lineHeight(.{ .size = c.theme.font_size }), m.icon_size) + 2 * m.inset;
        {
            const header = historyRow(c, row_h);
            defer header.end();
            if (self.return_to) |destination| {
                if (ui.button(c, tr(locale, "Back", "返回"), .{ .key = "git-history-back", .variant = .ghost }).clicked) {
                    self.show(destination);
                    c.changed = true;
                }
            }
            flexText(c, title, .{ .weight = .semibold });
            if (self.view == .graph) ui.text(c, tr(locale, "Dates in UTC", "日期使用 UTC"), .{ .color = c.theme.muted, .truncate = true });
            if (ui.iconButton(c, "close-git-history", tr(locale, "Close Git History", "关闭 Git 历史"), .close, .{ .size = row_h }).clicked) dialog.dismiss();
        }
        const body_h = @max(0, height - row_h - 3 * m.gap);
        switch (self.view) {
            .branches => self.drawBranches(c, locale, prefs, history, row_h, body_h),
            .graph => self.drawGraph(c, locale, prefs, history, width, row_h, body_h),
            .blame => self.drawBlame(c, locale, prefs, blame, avatars, row_h, body_h),
        }
    }

    fn drawBranches(self: *State, c: *ui.Context, locale: Locale, prefs: *const E.Settings, state: ?*const History, row_h: f32, height: f32) void {
        const history = state orelse return note(c, tr(locale, "Reading local branches…", "正在读取本地分支…"));
        const available = availableHeight(c, locale, history.status, row_h, height) orelse return;
        var branches: std.ArrayList(History.Branch) = .empty;
        for (history.branches) |branch| {
            if (std.mem.startsWith(u8, branch.ref, "refs/heads/")) branches.append(c.alloc(), branch) catch @panic("Git local branches");
        }
        if (branches.items.len == 0) return note(c, tr(locale, "No local branch tips are available.", "没有可用的本地分支尖端。"));
        note(c, tr(locale, "Select a branch to locate its tip in the graph. The working tree is not changed.", "选择分支可在图谱中定位其尖端，不会修改工作树。"));
        const list = ui.virtualList(c, "git-history-branches", branches.items.len, row_h, @max(0, available - row_h - c.theme.controls.gap));
        defer list.end();
        const authors = prefs.flag(.git_branch_picker_show_author_name, null);
        for (branches.items[list.first..list.stop]) |branch| {
            c.key(branch.ref);
            const row = historyRow(c, row_h);
            defer row.end();
            const name = frameText(c, branch.name);
            const marker = if (branch.current) tr(locale, "Current", "当前") else "";
            if (buttonRow(c, row, if (branch.current) print(c, "{s} ({s})", .{ name, marker }) else name, false)) self.revealCommit(c, branch.oid);
            flexText(c, name, .{ .weight = if (branch.current) .semibold else null });
            if (branch.current) ui.text(c, marker, .{ .color = c.theme.accent });
            if (commitIndex(history.commits, branch.oid)) |i| {
                const tip = history.commits[i];
                if (authors and tip.author.len > 0) flexText(c, frameText(c, tip.author), .{ .color = c.theme.muted });
                ui.text(c, date.label(c.alloc(), locale, tip.timestamp, .default), .{ .color = c.theme.muted, .truncate = true });
            }
            oidText(c, branch.oid);
        }
    }

    fn drawGraph(self: *State, c: *ui.Context, locale: Locale, prefs: *const E.Settings, state: ?*const History, width: f32, row_h: f32, height: f32) void {
        const history = state orelse return note(c, tr(locale, "Reading local history…", "正在读取本地历史…"));
        var available = availableHeight(c, locale, history.status, row_h, height) orelse return;
        if (self.selected) |selected| {
            if (commitIndex(history.commits, selected)) |i| {
                const commit = history.commits[i];
                const details = historyRow(c, row_h);
                ui.text(c, oidLabel(c, selected, false), .{ .mono = true, .truncate = true });
                const parents = if (locale == .zh_cn) print(c, "父提交：{d}", .{commit.parents.len}) else print(c, "Parents: {d}", .{commit.parents.len});
                flexText(c, parents, .{ .color = c.theme.muted });
                if (commit.author.len > 0) flexText(c, frameText(c, commit.author), .{});
                details.end();
            } else note(c, tr(locale, "The selected commit is outside the loaded local history.", "所选提交不在已加载的本地历史中。"));
            available = @max(0, available - row_h - c.theme.controls.gap);
        }
        if (history.commits.len == 0) return note(c, tr(locale, "No local commits are available.", "没有可用的本地提交。"));
        const layout = Graph.init(c.alloc(), history.commits) catch @panic("Git graph layout");
        const graph_w = @min(@max(20, width * 0.22), @as(f32, @floatFromInt(@max(1, layout.lanes))) * 15);
        const format = prefs.choice(E.version_control.GraphDateFormat, .git_graph_date_format, null);
        const reveal = if (self.reveal and self.selected != null) commitIndex(history.commits, self.selected.?) else null;
        if (reveal != null) self.reveal = false;
        const list = ui.virtualListReveal(c, "git-history-commits", history.commits.len, row_h, available, reveal);
        defer list.end();
        for (history.commits[list.first..list.stop], list.first..) |commit, i| {
            c.keyInt(std.hash.Wyhash.hash(0, &commit.oid));
            const row = historyRow(c, row_h);
            defer row.end();
            const selected = self.selected != null and oidEqual(commit.oid, self.selected.?);
            const summary = commitSummary(c, locale, &commit);
            if (buttonRow(c, row, print(c, "{s} {s}", .{ oidLabel(c, commit.oid, true), summary }), selected)) {
                self.selected = commit.oid;
                c.changed = true;
            }
            layout.draw(c, i, graph_w, row_h);
            if (history.head) |head| if (oidEqual(head, commit.oid)) {
                ui.text(c, "HEAD", .{ .color = c.theme.accent });
            };
            oidText(c, commit.oid);
            const refs = branchLabels(c, history, commit.oid);
            if (refs.len > 0) ui.text(c, refs, .{ .color = c.theme.accent, .truncate = true });
            flexText(c, summary, .{});
            ui.text(c, date.label(c.alloc(), locale, commit.timestamp, format), .{ .color = c.theme.muted, .truncate = true });
        }
    }

    fn drawBlame(self: *State, c: *ui.Context, locale: Locale, prefs: *const E.Settings, state: ?*const project.GitBlame, avatars: ?AvatarSource, row_h: f32, height: f32) void {
        const blame = state orelse return note(c, tr(locale, "Git blame is not available for the active file.", "当前文件没有可用的 Git 追溯信息。"));
        const available = availableHeight(c, locale, blame.status, row_h, height) orelse return;
        if (blame.lines.len == 0) return note(c, tr(locale, "No line attribution is available for this file.", "此文件没有可用的行归属信息。"));
        ui.text(c, frameText(c, blame.path), .{ .weight = .semibold, .truncate = true });
        c.key(blame.path);
        const container = ui.div(c).wFull().clip();
        defer container.end();
        const list = ui.virtualList(c, "git-history-blame", blame.lines.len, row_h, @max(0, available - row_h - c.theme.controls.gap));
        defer list.end();
        const avatar_source = if (prefs.flag(.git_blame_show_avatar, null)) avatars else null;
        for (list.first..list.stop) |i| {
            c.keyInt(i);
            const row = historyRow(c, row_h);
            defer row.end();
            const line = print(c, "{d}", .{i + 1});
            const commit = inline_blame.attribution(blame, i);
            if (commit) |item| {
                const author = if (item.author.len == 0) tr(locale, "Unknown author", "未知作者") else frameText(c, item.author);
                const oid = oidLabel(c, item.oid, true);
                const name = if (locale == .zh_cn) print(c, "第 {s} 行：{s}，{s}", .{ line, author, oid }) else print(c, "Line {s}: {s}, {s}", .{ line, author, oid });
                if (buttonRow(c, row, name, false)) self.revealCommit(c, item.oid);
                blameLineNumber(c, line, row_h);
                ui.text(c, oid, .{ .mono = true, .color = c.theme.muted });
                if (prefs.flag(.git_blame_show_avatar, null)) {
                    const image = if (avatar_source) |source| source.lookup(source.context, item) else null;
                    const side = @min(20, row_h);
                    if (image) |pixels| {
                        ui.image(c, pixels, author, .{ .width = .{ .px = side }, .height = .{ .px = side }, .shrink = 0 }) catch {};
                    } else authorIcon(c, side);
                }
                ui.text(c, author, .{ .truncate = true });
                flexText(c, commitSummary(c, locale, item), .{ .color = c.theme.muted });
                ui.text(c, date.label(c.alloc(), locale, item.timestamp, .default), .{ .color = c.theme.muted, .truncate = true });
            } else {
                blameLineNumber(c, line, row_h);
                flexText(c, tr(locale, "Unknown attribution", "未知归属"), .{ .color = c.theme.muted });
            }
        }
    }

    fn revealCommit(self: *State, c: *ui.Context, oid: Oid) void {
        self.return_to = self.view;
        self.view = .graph;
        self.selected = oid;
        self.reveal = true;
        c.changed = true;
    }
};

fn authorIcon(c: *ui.Context, side: f32) void {
    const radius = side / 2;
    const cv = ui.canvas(c, .{ .width = .{ .px = side }, .height = .{ .px = side }, .shrink = 0 });
    const ink = c.theme.muted;
    cv.circle(.{ .x = radius, .y = radius }, radius, c.theme.surface_pressed);
    cv.circle(.{ .x = radius, .y = side * 0.36 }, side * 0.13, ink);
    cv.rect(.{ .x = side * 0.26, .y = side * 0.55, .w = side * 0.48, .h = side * 0.24 }, ink, side * 0.12);
}

pub fn headCommit(history: *const History) ?*const History.Commit {
    const head = history.head orelse return null;
    return &history.commits[commitIndex(history.commits, head) orelse return null];
}

pub fn drawList(c: *ui.Context, locale: Locale, state: ?*const History, now: i64, height: f32) ?Oid {
    const history = state orelse {
        note(c, tr(locale, "Reading local history…", "正在读取本地历史…"));
        return null;
    };
    const m = c.theme.controls;
    const line = c.text.lineHeight(.{ .size = c.theme.font_size });
    const row_h = 2 * line + 2 * m.inset;
    const available = availableHeight(c, locale, history.status, line, height) orelse return null;
    const commits = headHistory(c.alloc(), history) catch @panic("Git history list");
    if (commits.len == 0) {
        const empty = ui.div(c).wFull().h(available).center().clip();
        defer empty.end();
        note(c, if (history.head == null) tr(locale, "No commits yet", "还没有提交") else tr(locale, "Current HEAD is not available locally", "本地无法读取当前 HEAD"));
        return null;
    }
    const list = ui.virtualList(c, "git-dock-history", commits.len, row_h, available);
    defer list.end();
    var selected: ?Oid = null;
    for (commits[list.first..list.stop]) |commit| {
        const key = oidLabel(c, commit.oid, false);
        c.key(key);
        const row = ui.div(c).wFull().h(row_h).shrink(0).px(m.inset).justifyCenter().clip();
        defer row.end();
        const summary = commitSummary(c, locale, commit);
        if (buttonRow(c, row, summary, false)) selected = commit.oid;
        ui.text(c, summary, .{ .truncate = true });
        ui.textf(c, .{ .size = c.theme.font_size * 0.83, .color = c.theme.muted, .truncate = true }, "{s}  ·  {s}  ·  {s}", .{
            if (commit.author.len != 0) commit.author else tr(locale, "Unknown author", "未知作者"),
            date.relative(c.alloc(), locale, commit.timestamp, now),
            key[0..7],
        });
    }
    return selected;
}

fn headHistory(a: std.mem.Allocator, history: *const History) ![]const *const History.Commit {
    const head = history.head orelse return &.{};
    var reachable: std.AutoHashMapUnmanaged(Oid, void) = .empty;
    defer reachable.deinit(a);
    var result: std.ArrayList(*const History.Commit) = .empty;
    errdefer result.deinit(a);
    try reachable.put(a, head, {});
    // Worker order places all descendants before their parents.
    for (history.commits) |*commit| {
        if (!reachable.contains(commit.oid)) continue;
        try result.append(a, commit);
        for (commit.parents) |parent| try reachable.put(a, parent, {});
    }
    return try result.toOwnedSlice(a);
}

fn availableHeight(c: *ui.Context, locale: Locale, status: project.GitReadStatus, row_h: f32, height: f32) ?f32 {
    const msg = switch (status) {
        .ready => return height,
        .partial => tr(locale, "Partial local history: some commits, branches or attribution could not be read.", "部分本地历史：无法读取某些提交、分支或归属信息。"),
        .not_repository => tr(locale, "There is no Git repository at the project root.", "项目根目录没有 Git 仓库。"),
        .unsupported => tr(locale, "Git data is unavailable for this repository layout, file or size.", "此仓库布局、文件或大小不支持读取 Git 数据。"),
        .unavailable => tr(locale, "Could not read Git data for the current selection.", "无法读取当前选择的 Git 数据。"),
    };
    note(c, msg);
    return if (status == .partial) @max(0, height - row_h - c.theme.controls.gap) else null;
}

fn blameLineNumber(c: *ui.Context, line: []const u8, row_h: f32) void {
    const col = ui.div(c).w(row_h * 1.8).shrink(0).clip();
    defer col.end();
    ui.text(c, line, .{ .mono = true, .color = c.theme.muted, .truncate = true });
}

fn historyRow(c: *ui.Context, height: f32) ui.Div {
    const m = c.theme.controls;
    return ui.div(c).row().wFull().h(height).shrink(0).itemsCenter().gap(m.inset).px(m.inset).clip();
}

fn buttonRow(c: *ui.Context, row: ui.Div, name: []const u8, selected: bool) bool {
    c.node(row.index).semantic = .{ .button = .{ .selected = selected } };
    const hit = row.interact(.{ .name = name, .cursor = .hand });
    if (selected or hit.hovered) _ = row.bg(if (selected) c.theme.surface_pressed else c.theme.surface_hover);
    if (c.focus == hit.id) _ = row.border(c.theme.focus, c.theme.controls.stroke);
    return hit.clicked;
}

fn flexText(c: *ui.Context, text: []const u8, opts: ui.TextOptions) void {
    const col = ui.div(c).w(0).grow(1).clip();
    defer col.end();
    var clipped = opts;
    clipped.truncate = true;
    ui.text(c, text, clipped);
}

fn note(c: *ui.Context, text: []const u8) void {
    ui.text(c, text, .{ .color = c.theme.muted, .truncate = true });
}

fn commitSummary(c: *ui.Context, locale: Locale, commit: *const History.Commit) []const u8 {
    return if (commit.summary.len == 0) tr(locale, "No commit subject", "无提交主题") else frameText(c, commit.summary);
}

fn branchLabels(c: *ui.Context, history: *const History, oid: Oid) []const u8 {
    var labels: std.ArrayList(u8) = .empty;
    for (history.branches) |branch| {
        if (!oidEqual(branch.oid, oid)) continue;
        if (labels.items.len != 0) labels.appendSlice(c.alloc(), ", ") catch @panic("Git refs");
        labels.appendSlice(c.alloc(), branch.name) catch @panic("Git refs");
    }
    return labels.items;
}

fn oidText(c: *ui.Context, oid: Oid) void {
    ui.text(c, oidLabel(c, oid, true), .{ .color = c.theme.muted, .mono = true });
}

fn oidLabel(c: *ui.Context, oid: Oid, short: bool) []const u8 {
    const hex = std.fmt.bytesToHex(oid, .lower);
    return frameText(c, if (short) hex[0..7] else &hex);
}

fn oidEqual(a: Oid, b: Oid) bool {
    return std.mem.eql(u8, &a, &b);
}

fn commitIndex(commits: []const History.Commit, oid: Oid) ?usize {
    for (commits, 0..) |commit, i| if (oidEqual(commit.oid, oid)) return i;
    return null;
}

fn frameText(c: *ui.Context, value: []const u8) []const u8 {
    return c.alloc().dupe(u8, value) catch @panic("Git history text");
}

fn print(c: *ui.Context, comptime fmt: []const u8, args: anytype) []const u8 {
    return c.alloc().print(fmt, args) catch @panic("Git history label");
}

test {
    _ = @import("git_history_date.zig");
    _ = @import("git_history_graph.zig");
    _ = @import("git_history_inline.zig");
}

test "Git branch picker reveals the graph without changing the current branch" {
    const t = std.testing;
    const Model = struct {
        state: State = .{},
        prefs: E.Settings = .{},
        history: History,

        fn draw(self: *@This(), c: *ui.Context) void {
            self.state.draw(c, .en, &self.prefs, &self.history, null, null);
        }
    };
    const tip: Oid = @splat(0x12);
    var model: Model = .{ .history = .{
        .arena = .init(t.allocator),
        .commits = &.{.{ .oid = tip, .parents = &.{}, .author = "Ada", .timestamp = 0, .summary = "Start" }},
        .branches = &.{
            .{ .name = "main", .ref = "refs/heads/main", .oid = @splat(42), .current = true },
            .{ .name = "feature", .ref = "refs/heads/feature", .oid = tip, .current = false },
            .{ .name = "origin/feature", .ref = "refs/remotes/origin/feature", .oid = tip, .current = false },
        },
    } };
    defer model.history.deinit();
    model.state.show(.branches);
    model.prefs.global[@backingInt(E.Id.git_branch_picker_show_author_name)] = .{ .flag = true };
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 700, .h = 500 } });
    defer tester.deinit();
    const view = ui.View.init(&model, Model.draw);
    tester.frame(view);
    try tester.expectText("Ada");
    try t.expect(!tester.has("origin/feature"));
    model.prefs.global[@backingInt(E.Id.git_branch_picker_show_author_name)] = .{ .flag = false };
    tester.frame(view);
    try t.expect(!tester.has("Ada"));
    try tester.click("feature");
    try t.expectEqual(State.View.graph, model.state.view);
    try t.expectEqual(@as(?Oid, tip), model.state.selected);
    try t.expect(model.history.branches[0].current);
    model.prefs.global[@backingInt(E.Id.git_graph_date_format)] = .{ .choice = @backingInt(E.version_control.GraphDateFormat.iso) };
    tester.frame(view);
    try tester.expectText("1970-01-01 00:00:00");
    try tester.expectText("1212121212121212121212121212121212121212");
    try tester.click("Back");
    try t.expectEqual(State.View.branches, model.state.view);
}

test "Git blame uses only supplied avatars and preserves unresolved lines" {
    const t = std.testing;
    const Model = struct {
        state: State = .{},
        prefs: E.Settings = .{},
        blame: project.GitBlame,
        with_avatar: bool = false,
        avatar_lookups: usize = 0,

        fn avatar(context: *anyopaque, commit: *const History.Commit) ?ui.Image {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.avatar_lookups += 1;
            return if (commit.oid[0] == 4) .{ .w = 1, .h = 1, .pixels = &.{0xff667788} } else null;
        }

        fn draw(self: *@This(), c: *ui.Context) void {
            self.state.draw(c, .en, &self.prefs, null, &self.blame, if (self.with_avatar) .{ .context = self, .lookup = avatar } else null);
        }
    };
    const oid: Oid = @splat(4);
    var model = Model{ .blame = .{
        .arena = .init(t.allocator),
        .path = "src/main.zig",
        .status = .partial,
        .lines = &.{ 0, null },
        .commits = &.{.{ .oid = oid, .parents = &.{}, .author = "Ada", .timestamp = 0, .summary = "Initial" }},
    } };
    defer model.blame.deinit();
    model.state.show(.blame);
    model.prefs.global[@backingInt(E.Id.git_blame_show_avatar)] = .{ .flag = true };
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 700, .h = 500 } });
    defer tester.deinit();
    const view = ui.View.init(&model, Model.draw);
    tester.frame(view);
    try tester.expectText("Unknown attribution");
    try t.expectEqual(@as(usize, 0), model.avatar_lookups);
    const with_placeholder = (try tester.find("Ada")).x;
    model.with_avatar = true;
    model.prefs.global[@backingInt(E.Id.git_blame_show_avatar)] = .{ .flag = false };
    tester.frame(view);
    try t.expectEqual(@as(usize, 0), model.avatar_lookups);
    try t.expect((try tester.find("Ada")).x < with_placeholder);
    model.prefs.global[@backingInt(E.Id.git_blame_show_avatar)] = .{ .flag = true };
    tester.frame(view);
    try t.expect(model.avatar_lookups > 0);
    try tester.click("Line 1: Ada, 0404040");
    try t.expectEqual(State.View.graph, model.state.view);
    try t.expectEqual(@as(?Oid, oid), model.state.selected);
}

test "Git dock history includes HEAD ancestry but not unrelated branch tips" {
    const t = std.testing;
    const Model = struct {
        history: History,
        selected: ?Oid = null,

        fn draw(self: *@This(), c: *ui.Context) void {
            if (drawList(c, .en, &self.history, 604900, 240)) |oid| self.selected = oid;
        }
    };
    const head: Oid = @splat(1);
    const base: Oid = @splat(2);
    var model: Model = .{ .history = .{
        .arena = .init(t.allocator),
        .head = head,
        .commits = &.{
            .{ .oid = @splat(3), .parents = &.{}, .author = "B", .timestamp = 100, .summary = "Other branch" },
            .{ .oid = head, .parents = &.{base}, .author = "Ada", .timestamp = 100, .summary = "Current tip" },
            .{ .oid = base, .parents = &.{}, .author = "Ada", .timestamp = 1, .summary = "Base" },
        },
    } };
    defer model.history.deinit();
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 390, .h = 280 } });
    defer tester.deinit();
    tester.frame(ui.View.init(&model, Model.draw));
    try tester.expectText("Ada  ·  1 week ago  ·  0101010");
    try t.expect(!tester.has("Other branch"));
    try tester.click("Current tip");
    try t.expectEqual(@as(?Oid, head), model.selected);
}
