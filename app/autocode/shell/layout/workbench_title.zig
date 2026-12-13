//! Workbench caption preferences and live project context.
const ui = @import("zigui_ui");
const Shell = @import("../root.zig").Shell;
const menu = @import("../menus/app_menu.zig");
const tr = @import("../settings/settings_content.zig").localized;

pub fn draw(s: *Shell, c: *ui.Context, enabled: menu.Commands, blocked: bool) ?menu.Command {
    const layout = if (s.workspace.editor_settings.get(.title_bar_button_layout, null)) |value| switch (value) {
        .text => |custom| ui.TitleBarButtonLayout.parse(custom),
        else => ui.TitleBarButtonLayout{},
    } else ui.TitleBarButtonLayout{};
    return s.menu.draw(c, s, @import("dock.zig").caption_height, !s.center.zoomed and s.left.panel.open, !s.center.zoomed and s.terminalOpen(), enabled, blocked, layout);
}

pub fn drawItems(s: *Shell, c: *ui.Context, height: f32, blocked: bool) ?menu.Command {
    const prefs = &s.workspace.editor_settings;
    const font = c.theme.font_size * 0.8125;
    const row = ui.div(c).row().wFull().hFull().itemsCenter().gap(2).px(5).clip();
    defer row.end();
    if (prefs.flag(.title_bar_show_project_items, null)) {
        const recent = tr(s.locale, "Recent Projects", "最近项目");
        const label = s.project_name orelse tr(s.locale, "Open Recent Project", "打开最近项目");
        const action = trigger(c, "title-recent", recent, label, null, font, height, blocked, s.project_name != null);
        if (action.clicked and !blocked) {
            s.navigation.openFor(.recent);
            s.navigation.anchor = action.id;
        }
    }
    if (!prefs.flag(.git_disable_git, null)) {
        const branch = if (prefs.flag(.title_bar_show_branch_name, null)) s.git_branch else null;
        const tree = if (prefs.flag(.title_bar_show_worktree_name, null)) s.git_worktree else null;
        const disabled = blocked or (s.security.mode != .trusted and s.security.mode != .blanket);
        if (tree) |name| {
            const action = trigger(c, "title-worktree", tr(s.locale, "Worktree", "工作树"), name, .worktree, font, height, disabled, false);
            if (action.clicked and !disabled) s.title_worktrees = .{ .open = true, .anchor = action.id, .load = true };
        }
        if (tree != null and branch != null) ui.text(c, "/", .{ .size = font, .color = c.theme.muted.withAlpha(0.45) });
        if (branch) |name| {
            const changed = prefs.flag(.title_bar_show_branch_status_icon, null) and prefs.flag(.git_enable_status, null) and
                s.active_tab == .workspace and !s.workspace.masked and !s.workspace.edit_private and
                (if (s.workspace.git_markers) |marks| marks.len != 0 else false);
            const action = trigger(c, "title-git-branches", tr(s.locale, "Local Branches", "本地分支"), name, if (changed) .modified else .branch, font, height, disabled, false);
            if (action.clicked and !disabled) {
                s.git_history.show(.branches);
                s.git_history.branch_anchor = action.id;
            }
        }
    }
    if (s.project_name == null and prefs.flag(.title_bar_show_onboarding_banner, null)) {
        const label = s.locale.text(.open_folder);
        if (trigger(c, "title-open-project", label, label, null, font, height, blocked, false).clicked and !blocked) return .open_folder;
    }
    return null;
}

const Glyph = enum { worktree, branch, modified };

fn trigger(c: *ui.Context, key: []const u8, name: []const u8, label: []const u8, glyph: ?Glyph, font: f32, height: f32, disabled: bool, strong: bool) ui.input.Interaction {
    const th = c.theme;
    const ink = if (disabled or !strong) th.muted else th.text;
    c.key(key);
    const box = ui.div(c).row().h(@max(0, height - 4)).maxW(if (glyph == null) 208 else 164).gap(4).px(5).itemsCenter().rounded(th.radius).clip();
    defer box.end();
    const hit = box.interact(.{ .name = name, .focusable = !disabled, .cursor = if (disabled) .arrow else .hand });
    c.node(box.index).semantic = .{ .button = .{ .disabled = disabled } };
    if (!disabled and (hit.hovered or hit.pressed)) _ = box.bg(if (hit.pressed) th.surface_pressed else th.surface_hover);
    if (hit.focused and !disabled) _ = box.border(th.focus, th.controls.stroke);
    if (glyph) |icon| drawGlyph(c, icon, th.muted, font);
    ui.text(c, label, .{ .size = font, .color = ink, .weight = if (strong) .semibold else null, .truncate = true });
    return hit;
}

fn drawGlyph(c: *ui.Context, glyph: Glyph, ink: ui.Color, font: f32) void {
    const u = @max(10, @min(16, font + 1)) / 12;
    const size = 12 * u;
    const canvas = ui.canvas(c, .{ .width = .{ .px = size }, .height = .{ .px = size }, .shrink = 0 });
    const stroke: ui.Stroke = .{ .width = @max(1, u), .color = ink };
    switch (glyph) {
        .worktree => {
            canvas.polyline(&.{ .{ .x = u, .y = 6 * u }, .{ .x = 5 * u, .y = 6 * u }, .{ .x = 10 * u, .y = u } }, stroke);
            canvas.line(.{ .x = 6.5 * u, .y = 7.5 * u }, .{ .x = 10 * u, .y = 11 * u }, stroke);
            for ([_]f32{ 1, 11 }) |y| canvas.polyline(&.{ .{ .x = 7 * u, .y = y * u }, .{ .x = 10 * u, .y = y * u }, .{ .x = 10 * u, .y = (if (y == 1) @as(f32, 4) else 8) * u } }, stroke);
        },
        .branch => {
            canvas.line(.{ .x = 3 * u, .y = 4.5 * u }, .{ .x = 3 * u, .y = 8 * u }, stroke);
            canvas.polyline(&.{ .{ .x = 3 * u, .y = 8 * u }, .{ .x = 5 * u, .y = 5.7 * u }, .{ .x = 7.8 * u, .y = 4 * u } }, stroke);
            for ([_]ui.Point{ .{ .x = 3 * u, .y = 3 * u }, .{ .x = 3 * u, .y = 9.5 * u }, .{ .x = 9.2 * u, .y = 3.5 * u } }) |point| canvas.ring(point, 1.5 * u, stroke.width, ink);
        },
        .modified => {
            canvas.polyline(&.{ .{ .x = 2 * u, .y = 2 * u }, .{ .x = 10 * u, .y = 2 * u }, .{ .x = 10 * u, .y = 10 * u }, .{ .x = 2 * u, .y = 10 * u }, .{ .x = 2 * u, .y = 2 * u } }, stroke);
            canvas.circle(.{ .x = 6 * u, .y = 6 * u }, 1.25 * u, ink);
        },
    }
}
