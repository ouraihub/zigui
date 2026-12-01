//! Workbench caption preferences and live project context.
const ui = @import("zigui_ui");
const Shell = @import("root.zig").Shell;
const menu = @import("app_menu.zig");
const tr = @import("settings_content.zig").localized;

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
    const gap = c.theme.controls.gap;
    const row = ui.div(c).row().wFull().hFull().px(gap).gap(gap).itemsCenter().clip();
    defer row.end();
    if (!s.native_caption) {
        const title = if (prefs.flag(.title_bar_show_project_items, null) and s.project_name != null)
            s.caption(c.alloc().alloc(u8, 1024) catch @panic("workbench caption: out of memory"))
        else
            "Autocode";
        ui.text(c, title, .{ .size = font, .truncate = true });
    }
    if (s.git_branch) |branch| {
        if (prefs.flag(.title_bar_show_worktree_name, null)) if (s.project_name) |name| {
            if (ui.button(c, name, .{
                .key = "title-worktree",
                .accessible_name = tr(s.locale, "Open worktree files", "打开工作树文件"),
                .height = height - 2,
                .variant = .ghost,
                .truncate = true,
                .disabled = blocked or s.workspace.status != .ready,
            }).clicked) return .go_to_file;
        };
        if (prefs.flag(.title_bar_show_branch_name, null))
            ui.text(c, branch, .{ .size = font, .truncate = true });
        if (prefs.flag(.title_bar_show_branch_status_icon, null)) {
            const marks = if (s.active_tab == .workspace and !s.workspace.masked and !s.workspace.edit_private)
                s.workspace.git_markers
            else
                null;
            const changed = if (marks) |items| items.len != 0 else false;
            ui.icon(c, if (changed) .pencil else .split_pane, if (changed)
                tr(s.locale, "Active file differs from Git HEAD", "当前文件与 Git HEAD 不同")
            else
                tr(s.locale, "Git branch", "Git 分支"));
        }
    }
    if (s.project_name == null and prefs.flag(.title_bar_show_onboarding_banner, null)) {
        if (ui.button(c, s.locale.text(.open_folder), .{
            .key = "title-open-project",
            .height = height - 2,
            .variant = .ghost,
            .truncate = true,
            .disabled = blocked,
        }).clicked) return .open_folder;
    }
    return null;
}
