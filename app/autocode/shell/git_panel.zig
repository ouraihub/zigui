//! Git status view. A click emits a borrowed, workspace-relative open intent.
const std = @import("std");
const ui = @import("zigui_ui");
const Locale = @import("autocode_i18n").Locale;
const E = @import("autocode_settings_contract").editor;
const P = E.panels;
const project = @import("autocode_project_contract");
const Change = project.GitChange;
const Result = project.GitPanelResult;
const Icons = @import("file_icons.zig").Icons;

pub const Selection = struct { path: []const u8, action: P.GitClickBehavior, staged: bool };

pub fn count(prefs: *const E.Settings, state: ?*const Result) ?usize {
    if (!prefs.flag(.git_panel_show_count_badge, null)) return null;
    const result = state orelse return null;
    // Partial counts must not appear to be exact in the status bar.
    return if (result.* == .ready and !result.ready.limited and result.ready.comparison != .default_unavailable) result.ready.changes.len else null;
}

pub fn drawConfigured(c: *ui.Context, locale: Locale, prefs: *const E.Settings, height: f32, state: ?*const Result, icons: Icons, system_auto_hide: bool, actions: *@import("git_actions.zig").State, trusted: bool) ?Selection {
    const result = state orelse return message(c, local(locale, "Reading Git changes…", "正在读取 Git 更改…"));
    const snapshot = switch (result.*) {
        .not_repository => return message(c, local(locale, "No Git repository at the project root.", "项目根目录没有 Git 仓库。")),
        .unsupported => return message(c, local(locale, "Git status unavailable for this repository layout or size. This view needs a local .git directory, a Git index v2/v3, and loose HEAD commit and tree objects.", "此仓库布局或大小不支持读取 Git 状态。需要本地 .git 目录、Git v2/v3 索引，以及松散存储的 HEAD 提交和树对象。")),
        .unavailable => return message(c, local(locale, "Could not read Git status.", "无法读取 Git 状态。")),
        .ready => |s| s,
    };
    if (snapshot.comparison == .default_unavailable) return message(c, local(locale, "No verified local merge base for the default branch.", "无法确认当前分支与默认分支的共同祖先。"));
    if (snapshot.changes.len == 0 and !snapshot.limited) {
        const empty = ui.div(c).wFull().h(height).shrink(0).center().clip();
        defer empty.end();
        return message(c, if (snapshot.comparison == .default_branch) local(locale, "No changes from the default branch", "相对于默认分支没有更改") else local(locale, "No changes to commit", "没有要提交的更改"));
    }
    const tree = prefs.flag(.git_panel_tree_view, null);
    const diff_enabled = !prefs.flag(.git_disable_git, null) and prefs.flag(.git_enable_diff, null);
    const group = prefs.choice(P.GitGroupBy, .git_panel_group_by, null);
    const sorting = prefs.choice(P.GitSortBy, .git_panel_sort_by, null);
    const file_icons = prefs.flag(.git_panel_file_icons, null);
    const status_style = prefs.choice(P.GitStatusStyle, .git_panel_status_style, null);
    const indicator = prefs.choice(P.FolderIndicator, .git_panel_folder_indicator, null);
    const stats = diff_enabled and prefs.flag(.git_panel_diff_stats, null);
    const bar = if (prefs.get(.git_panel_scrollbar_show, null)) |v| @as(E.ShowScrollbar, @fromBackingInt(@intCast(v.choice))) else prefs.choice(E.ShowScrollbar, .scrollbar_show, null);
    const m = c.theme.controls;
    const row_h = @max(c.text.lineHeight(.{ .size = c.theme.font_size }), m.icon_size) + 2 * m.inset;
    const rows = makeRows(c.alloc(), snapshot.changes, tree, group, sorting) catch return message(c, local(locale, "Could not display Git changes.", "无法显示 Git 更改。"));
    if (snapshot.limited) {
        ui.text(c, local(locale, "Partial Git status", "部分 Git 状态"), .{ .color = c.theme.muted, .truncate = true });
    }
    const list = ui.virtualList(c, "git-changes", rows.len, row_h, @max(0, height - if (snapshot.limited) row_h + m.inset else 0));
    const hover = c.window_active and if (c.rectOf(list.area.row.id())) |rect| rect.contains(c.input.pointer) else false;
    defer list.endWithScrollbar(switch (bar) {
        .always => true,
        .system => hover or !system_auto_hide,
        .never => false,
        .auto => hover,
    });
    var open: ?Selection = null;
    const click = if (diff_enabled) prefs.choice(P.GitClickBehavior, .git_panel_entry_primary_click_action, null) else .view_file;
    const path_style = prefs.choice(E.version_control.PathStyle, .git_path_style, null);
    for (rows[list.first..list.stop]) |entry| {
        const key: []const u8 = switch (entry.payload) {
            .header => "",
            .folder => |path| path,
            .file => |file| file.path,
        };
        const tag: std.meta.Tag(@TypeOf(entry.payload)) = entry.payload;
        c.keyInt(std.hash.Wyhash.hash(@as(u64, @backingInt(entry.group)) * 3 + @backingInt(tag), key));
        const row = ui.div(c).row().wFull().h(row_h).shrink(0).px(m.inset).gap(m.inset).itemsCenter().clip();
        defer row.end();
        const indent = @as(f32, @floatFromInt(@min(entry.depth, 8))) * m.gap;
        if (indent != 0) ui.div(c).w(indent).shrink(0).end();
        switch (entry.payload) {
            .header => ui.text(c, groupLabel(entry.group, locale), .{ .weight = .semibold, .truncate = true }),
            .folder => |path| {
                if (indicator != .icon) icons.chevron(c, true);
                if (indicator != .chevron) icons.folder(c, base(path), true);
                const name = c.alloc().dupe(u8, path[entry.skip..]) catch @panic("Git directory label");
                ui.text(c, name, .{ .color = c.theme.muted, .truncate = true });
            },
            .file => |file| {
                const path = c.alloc().dupe(u8, file.path) catch @panic("Git panel path");
                const contents = ui.div(c).row().w(0).grow(1).hFull().itemsCenter().gap(m.inset).clip();
                if (click != .view_file or file.openable) {
                    const action = contents.interact(.{ .name = path, .cursor = .hand });
                    c.node(contents.index).semantic = .{ .button = .{} };
                    if (action.hovered) _ = row.bg(c.theme.surface_hover);
                    if (c.focus == action.id) _ = contents.border(c.theme.focus, m.stroke);
                    if (action.clicked) open = .{ .path = file.path, .action = click, .staged = entry.group == .staged or file.worktree == null };
                }
                const staged = if (entry.group == .unstaged) null else file.staged;
                const worktree = if (entry.group == .staged) null else file.worktree;
                const selected = worktree orelse staged.?;
                if (status_style == .icon) {
                    if (staged) |status| statusIcon(c, status, locale, .staged);
                    if (worktree) |status| statusIcon(c, status, locale, .unstaged);
                }
                if (file_icons) icons.file(c, base(file.path));
                const label = ui.div(c).grow(1).w(0).clip();
                ui.text(c, if (tree) base(path) else pathLabel(c.alloc(), path, path_style), .{
                    .truncate = true,
                    .color = if (status_style == .label_color) color(c, selected) else c.theme.text,
                });
                label.end();
                if (status_style == .label_color) {
                    if (staged) |s| statusText(c, s, .staged);
                    if (worktree) |s| statusText(c, s, .unstaged);
                }
                if (stats) {
                    if (staged != null) if (file.staged_stats) |value| statText(c, value, if (entry.group == .staged) "" else "I ");
                    if (worktree != null) if (file.worktree_stats) |value| statText(c, value, if (staged == null or entry.group == .unstaged) "" else "W ");
                }
                contents.end();
                if (trusted and snapshot.comparison == .head and file.staged != .conflict) actions.drawRow(c, locale, file.path, staged != null, worktree != null, row_h);
            },
        }
    }
    return open;
}

const Group = enum { none, staged, unstaged, conflict, modified, added, deleted, untracked };
const Row = struct {
    group: Group,
    depth: usize = 0,
    skip: usize = 0,
    payload: union(enum) { header, folder: []const u8, file: *const Change },
};
const Item = struct { group: Group, change: *const Change };
const Sort = struct { tree: bool, by: P.GitSortBy };

fn makeRows(allocator: std.mem.Allocator, changes: []const Change, tree: bool, grouping: P.GitGroupBy, sorting: P.GitSortBy) ![]Row {
    const items = try allocator.alloc(Item, changes.len * (if (grouping == .staging) @as(usize, 2) else 1));
    var used: usize = 0;
    for (changes) |*change| {
        if (grouping == .staging) {
            if (change.staged != null) {
                items[used] = .{ .group = .staged, .change = change };
                used += 1;
            }
            if (change.worktree != null) {
                items[used] = .{ .group = .unstaged, .change = change };
                used += 1;
            }
        } else {
            const status = if (change.staged == .conflict) .conflict else change.worktree orelse change.staged orelse continue;
            items[used] = .{ .group = if (grouping == .none) .none else groupFor(status), .change = change };
            used += 1;
        }
    }
    std.mem.sortUnstable(Item, items[0..used], Sort{ .tree = tree, .by = sorting }, less);
    var rows: std.ArrayList(Row) = .empty;
    var prev: ?Group = null;
    var parent: []const u8 = "";
    for (items[0..used]) |item| {
        const g = item.group;
        if (prev != g) {
            if (g != .none) try rows.append(allocator, .{ .group = g, .payload = .header });
            prev = g;
            parent = "";
        }
        const path = item.change.path;
        const folder = if (std.mem.lastIndexOfScalar(u8, path, '/')) |at| path[0..at] else "";
        // Emit only new ancestors. Component order keeps all descendants contiguous.
        if (tree and folder.len != 0) {
            var parts = std.mem.splitScalar(u8, folder, '/');
            var start: usize = 0;
            var depth: usize = 0;
            while (parts.next()) |part| : (depth += 1) {
                const end = start + part.len;
                const prefix = folder[0..end];
                if (!std.mem.startsWith(u8, parent, prefix) or (end != parent.len and parent[end] != '/')) {
                    try rows.append(allocator, .{ .group = g, .depth = depth, .skip = start, .payload = .{ .folder = prefix } });
                }
                start = end + 1;
            }
        }
        parent = folder;
        try rows.append(allocator, .{ .group = g, .depth = if (tree) std.mem.count(u8, path, "/") else 0, .payload = .{ .file = item.change } });
    }
    return rows.items;
}

fn less(sort: Sort, a: Item, b: Item) bool {
    if (a.group != b.group) return @backingInt(a.group) < @backingInt(b.group);
    const l = a.change.path;
    const r = b.change.path;
    if (sort.tree) {
        var left = std.mem.splitScalar(u8, l, '/');
        var right = std.mem.splitScalar(u8, r, '/');
        while (left.next()) |x| {
            const y = right.next() orelse return false;
            if (sort.by == .name and (left.peek() == null) != (right.peek() == null)) return left.peek() != null;
            const order = std.mem.order(u8, x, y);
            if (order != .eq) return order == .lt;
        }
        return right.peek() != null;
    }
    if (sort.by == .name) {
        const by_name = std.mem.order(u8, base(l), base(r));
        if (by_name != .eq) return by_name == .lt;
    }
    return std.mem.order(u8, l, r) == .lt;
}

fn groupFor(status: Change.Status) Group {
    return switch (status) {
        .added => .added,
        .modified => .modified,
        .deleted => .deleted,
        .untracked => .untracked,
        .conflict => .conflict,
    };
}

fn groupLabel(group: Group, locale: Locale) []const u8 {
    return switch (group) {
        .none => "",
        .staged => local(locale, "Staged", "已暂存"),
        .unstaged => local(locale, "Unstaged", "未暂存"),
        .conflict => local(locale, "Conflicts", "冲突"),
        .modified => local(locale, "Modified", "已修改"),
        .added => local(locale, "Added", "已添加"),
        .deleted => local(locale, "Deleted", "已删除"),
        .untracked => local(locale, "Untracked", "未跟踪"),
    };
}

fn color(c: *ui.Context, status: Change.Status) ui.Color {
    return switch (status) {
        .added, .untracked => if (c.theme.text.r > 0.5) .hex(0x67cf8a) else .hex(0x1b753e),
        .deleted, .conflict => if (c.theme.text.r > 0.5) .hex(0xff9393) else .hex(0xb32e36),
        .modified => c.theme.accent,
    };
}

fn statusIcon(c: *ui.Context, status: Change.Status, locale: Locale, area: Group) void {
    const icon: ui.Icon = switch (status) {
        .added => .plus,
        .modified => .pencil,
        .deleted => .minus,
        .untracked => .file,
        .conflict => .bolt,
    };
    const name = c.alloc().print("{s}: {s}", .{ groupLabel(area, locale), groupLabel(groupFor(status), locale) }) catch groupLabel(groupFor(status), locale);
    ui.icon(c, icon, name);
}

fn statusText(c: *ui.Context, status: Change.Status, area: Group) void {
    const code: []const u8 = switch (status) {
        .added => "A",
        .modified => "M",
        .deleted => "D",
        .untracked => "?",
        .conflict => "!",
    };
    ui.textf(c, .{ .mono = true, .color = color(c, status) }, "{s}:{s}", .{ if (area == .staged) "I" else "W", code });
}

fn statText(c: *ui.Context, stats: Change.Stats, prefix: []const u8) void {
    ui.textf(c, .{ .mono = true, .color = c.theme.muted }, "{s}+{d} −{d}", .{ prefix, stats.added, stats.deleted });
}

fn base(path: []const u8) []const u8 {
    return path[if (std.mem.lastIndexOfScalar(u8, path, '/')) |at| at + 1 else 0..];
}

/// Formats a frame-owned path for display only. Keep the original path for row IDs and actions.
pub fn pathLabel(a: std.mem.Allocator, path: []const u8, style: E.version_control.PathStyle) []const u8 {
    if (style == .file_path_first) return path;
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return path;
    return a.print("{s} — {s}", .{ path[slash + 1 ..], path[0..slash] }) catch @panic("Git path label");
}

fn local(locale: Locale, en: []const u8, zh: []const u8) []const u8 {
    return if (locale == .zh_cn) zh else en;
}

fn message(c: *ui.Context, text: []const u8) ?Selection {
    ui.text(c, text, .{ .color = c.theme.muted, .wrap = true });
    return null;
}

test "Git grouping duplicates dual-stage entries but badge counts paths once" {
    const t = std.testing;
    var state: Result = .{ .ready = .{ .arena = .init(t.allocator), .changes = &.{
        .{ .path = "src/start.zig", .staged = .added, .worktree = .modified, .openable = true },
        .{ .path = "src/old.zig", .staged = .deleted },
    } } };
    defer state.deinit();
    const prefs: E.Settings = .{};
    try t.expectEqual(@as(?usize, 2), count(&prefs, &state));
    const rows = try makeRows(state.ready.arena.allocator(), state.ready.changes, true, .staging, .name);
    try t.expectEqual(@as(usize, 7), rows.len);
    try t.expectEqualStrings("src/old.zig", rows[2].payload.file.path);
    try t.expectEqual(Group.unstaged, rows[4].group);
}

test "Git panel path style leaves file intents unchanged and disabled diffs open files" {
    const t = std.testing;
    const Fixture = struct {
        prefs: E.Settings = .{},
        state: Result,
        actions: @import("git_actions.zig").State = .{},
        open: ?Selection = null,

        fn draw(self: *@This(), c: *ui.Context) void {
            if (drawConfigured(c, .en, &self.prefs, 200, &self.state, .{}, false, &self.actions, true)) |selection| self.open = selection;
        }
    };
    var fixture: Fixture = .{ .state = .{ .ready = .{ .arena = .init(t.allocator), .changes = &.{
        .{ .path = "src/main.zig", .worktree = .modified, .worktree_stats = .{ .added = 3, .deleted = 2 }, .openable = true },
        .{ .path = "src/gone.zig", .worktree = .deleted },
    } } } };
    defer fixture.state.deinit();
    fixture.prefs.global[@backingInt(E.Id.git_panel_tree_view)] = .{ .flag = false };
    fixture.prefs.global[@backingInt(E.Id.git_panel_diff_stats)] = .{ .flag = true };
    fixture.prefs.global[@backingInt(E.Id.git_panel_entry_primary_click_action)] = .{ .choice = @backingInt(P.GitClickBehavior.file_diff) };
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 460, .h = 240 } });
    defer tester.deinit();
    const view = ui.View.init(&fixture, Fixture.draw);
    tester.frame(view);
    try tester.expectText("main.zig — src");
    try tester.expectText("+3 −2");
    try tester.click("src/main.zig");
    try t.expectEqual(P.GitClickBehavior.file_diff, fixture.open.?.action);

    fixture.prefs.global[@backingInt(E.Id.git_path_style)] = .{ .choice = @backingInt(E.version_control.PathStyle.file_path_first) };
    fixture.prefs.global[@backingInt(E.Id.git_enable_diff)] = .{ .flag = false };
    tester.frame(view);
    try t.expect(!tester.has("main.zig — src"));
    try t.expect(!tester.has("+3 −2"));
    try t.expect(!(try tester.node("src/gone.zig")).interactive);
    try tester.expectText("Stage: src/main.zig");
    try tester.click("src/main.zig");
    try t.expectEqual(P.GitClickBehavior.view_file, fixture.open.?.action);
    try t.expectEqualStrings("src/main.zig", fixture.open.?.path);
}
