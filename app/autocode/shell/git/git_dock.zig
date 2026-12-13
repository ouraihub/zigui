//! The workbench Git dock: local changes and the current HEAD's history.
const ui = @import("zigui_ui");
const Shell = @import("../root.zig").Shell;
const project = @import("autocode_project_contract");
const Snapshot = project.GitPanelResult.Snapshot;
const panel = @import("git_panel.zig");
const history_view = @import("git_history.zig");
const tr = @import("../settings/settings_content.zig").localized;

pub const State = struct {
    tab: enum { changes, history } = .changes,
    refresh_requested: bool = false,
    now: i64 = 0,
};

pub fn draw(s: *Shell, c: *ui.Context, height: f32) void {
    const prefs = &s.workspace.editor_settings;
    const locale = s.locale;
    const trusted = s.security.mode == .trusted or s.security.mode == .blanket;
    const m = c.theme.controls;
    const row_h = @max(c.text.lineHeight(.{ .size = c.theme.font_size }), m.icon_size) + 2 * m.inset;
    if (prefs.flag(.git_disable_git, null)) {
        ui.text(c, tr(locale, "Git integration is disabled.", "Git 集成已关闭。"), .{ .wrap = true, .color = c.theme.muted });
        return;
    }
    {
        const tabs = ui.div(c).row().wFull().h(row_h).gap(m.stroke).shrink(0).clip();
        defer tabs.end();
        const changes = ui.workbench_controls.tabContent(c, "git-changes-tab", tr(locale, "Changes", "更改"), s.git_dock.tab == .changes);
        _ = changes.box.wFull().px(m.inset).clip();
        ui.text(c, tr(locale, "Changes", "更改"), .{ .truncate = true });
        changes.box.end();
        const history = ui.workbench_controls.tabContent(c, "git-history-tab", tr(locale, "History", "历史记录"), s.git_dock.tab == .history);
        _ = history.box.wFull().px(m.inset).clip();
        ui.text(c, tr(locale, "History", "历史记录"), .{ .truncate = true });
        history.box.end();
        if (changes.response.clicked or history.response.clicked) {
            s.git_dock.tab = if (changes.response.clicked) .changes else .history;
            c.changed = true;
        }
    }
    const history = if (trusted) (if (s.git_history_data) |*data| data else null) else null;
    const available = @max(0, height - row_h - m.inset);
    if (s.git_dock.tab == .history) {
        if (trusted) {
            const avatars = if (s.git_history.open or s.git_history_list.open != null) null else s.git_avatars;
            @import("git_history_list.zig").draw(&s.git_history_list, c, locale, prefs, history, avatars, s.git_dock.now, available);
        } else ui.text(c, tr(locale, "Trust this project to read its Git history.", "信任此项目后才能读取 Git 历史。"), .{ .wrap = true, .color = c.theme.muted });
        return;
    }
    if (!prefs.flag(.git_enable_status, null)) {
        ui.text(c, tr(locale, "Git status is disabled in Version Control settings.", "版本控制设置中已关闭 Git 状态。"), .{ .wrap = true, .color = c.theme.muted });
        return;
    }
    const result = if (s.git_panel) |*value| value else null;
    const snapshot = if (result != null and result.?.* == .ready) &result.?.ready else null;
    const notice_h = s.git_actions.drawNotice(c, locale, row_h) + s.git_remote.drawNotice(c, locale, row_h);
    drawToolbar(s, c, snapshot, trusted, row_h);
    const tip = if (history) |data| history_view.headCommit(data) else null;
    const show_composer = trusted and snapshot != null and snapshot.?.comparison == .head and available - notice_h >= 3 * (row_h + m.inset);
    const fixed = notice_h + 2 * (row_h + m.inset);
    const room = @max(0, available - fixed);
    const show_tip = tip != null and room >= 3 * row_h;
    const show_init = trusted and result != null and result.?.* == .not_repository and room >= 2 * row_h;
    const footer_h = (if (show_tip) row_h + m.inset else 0) + (if (show_composer or show_init) row_h + m.inset else 0);
    const editor_h = if (show_composer and room - footer_h >= 4 * row_h) @min(100, (room - footer_h) * 0.36) else 0;
    const input_h = if (editor_h > 0) editor_h + 2 * m.button_pad_y + m.inset else 0;
    const list_h = @max(0, room - footer_h - input_h);
    {
        const body = ui.div(c).wFull().h(list_h).shrink(0).clip();
        defer body.end();
        if (panel.drawConfigured(c, locale, prefs, list_h, result, s.workspace.icons, s.workspace.system_auto_hide_scrollbars, &s.git_actions, trusted)) |selection| {
            switch (selection.action) {
                .view_file => @import("../layout/center.zig").stageTab(s, selection.path, .direct),
                .file_diff, .project_diff => s.git_diff.show(selection),
            }
        }
    }
    {
        const branch = ui.div(c).row().wFull().h(row_h).gap(m.inset).itemsCenter().shrink(0).clip();
        defer branch.end();
        ui.icon(c, .git_branch, null);
        const name = ui.div(c).wFull().itemsStart().clip();
        if (s.git_branch) |label| {
            if (ui.button(c, label, .{ .key = "git-local-branches", .accessible_name = tr(locale, "Local Branches", "本地分支"), .variant = .ghost, .disabled = !trusted, .truncate = true }).clicked) s.git_history.show(.branches);
        } else ui.text(c, tr(locale, "No branch", "无分支"), .{ .color = c.theme.muted, .truncate = true });
        name.end();
        s.git_remote.drawButtons(c, locale, trusted, row_h);
        if (ui.iconButton(c, "git-refresh-local", tr(locale, "Refresh local Git data", "刷新本地 Git 数据"), .refresh, .{ .size = row_h }).clicked) s.git_dock.refresh_requested = true;
    }
    if (show_composer) {
        s.git_actions.drawComposer(c, locale, prefs, snapshot, trusted, row_h, editor_h);
    } else if (show_init) {
        if (ui.button(c, tr(locale, "Initialize Repository…", "初始化仓库…"), .{ .height = row_h, .truncate = true }).clicked) s.git_actions.beginInit();
    }
    if (show_tip) {
        const footer = ui.div(c).row().wFull().h(row_h).gap(m.inset).itemsCenter().shrink(0).clip();
        defer footer.end();
        const summary = ui.div(c).w(0).grow(1).clip();
        const text = tip.?.summary;
        ui.text(c, c.alloc().dupe(u8, text) catch @panic("Git tip"), .{ .truncate = true });
        summary.end();
        if (ui.iconButton(c, "git-graph", tr(locale, "Graph", "图谱"), .git_branch, .{ .size = row_h }).clicked) s.git_history.show(.graph);
        const space = &s.workspace;
        if (ui.iconButton(c, "git-blame", tr(locale, "Blame", "追溯"), .file, .{
            .size = row_h,
            .disabled = space.edit == null or space.edit_private or space.edit_dirty or space.linked_preview or space.masked or space.edit_read_only,
        }).clicked) s.git_history.show(.blame);
    }
}

fn drawToolbar(s: *Shell, c: *ui.Context, snapshot: ?*const Snapshot, trusted: bool, row_h: f32) void {
    const locale = s.locale;
    const row = ui.div(c).row().wFull().h(row_h).gap(c.theme.controls.inset).itemsCenter().shrink(0).clip();
    defer row.end();
    if (snapshot != null and snapshot.?.comparison != .head) {
        ui.text(c, tr(locale, "Default Branch · Read-only", "默认分支 · 只读"), .{ .truncate = true, .color = c.theme.muted });
        ui.spacer(c);
    }
    const first = if (snapshot != null and snapshot.?.changes.len != 0) &snapshot.?.changes[0] else null;
    const view = ui.div(c).w(0).grow(1).clip();
    if (ui.button(c, tr(locale, "View Diff", "查看差异"), .{
        .key = "git-view-diff",
        .variant = .ghost,
        .height = row_h,
        .truncate = true,
        .disabled = first == null or !s.workspace.editor_settings.flag(.git_enable_diff, null),
    }).clicked) s.git_diff.show(.{ .path = first.?.path, .action = .project_diff, .staged = first.?.worktree == null });
    view.end();
    if (ui.iconButton(c, "git-panel-settings", tr(locale, "Version Control Settings", "版本控制设置"), .filter, .{ .size = row_h }).clicked) s.preferences.show(.version_control);
    if (!trusted or (snapshot != null and snapshot.?.comparison != .head)) return;
    var staged: usize = 0;
    var unstaged: usize = 0;
    var conflict = false;
    if (snapshot) |data| for (data.changes) |change| {
        if (change.staged != null) staged += 1;
        if (change.worktree != null) unstaged += 1;
        conflict = conflict or change.staged == .conflict;
    };
    const allowed = snapshot != null and !snapshot.?.limited and snapshot.?.head_digest != null and !conflict;
    const stage = unstaged != 0 or staged == 0;
    const caption = if (stage) tr(locale, "Stage All", "全部暂存") else tr(locale, "Unstage All", "全部取消暂存");
    if (ui.button(c, caption, .{ .key = "git-batch", .height = row_h, .disabled = !allowed or staged + unstaged == 0, .truncate = true }).clicked) {
        s.git_actions.request = if (stage) .stage_all else .unstage_all;
    }
    if (allowed and staged != 0 and unstaged != 0) {
        if (ui.iconButton(c, "git-unstage-all", tr(locale, "Unstage All", "全部取消暂存"), .minus, .{ .size = row_h }).clicked) s.git_actions.request = .unstage_all;
    }
}
