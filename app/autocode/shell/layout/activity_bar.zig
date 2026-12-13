//! Activity rail and its management-menu anchor.
const ui = @import("zigui_ui");
const Shell = @import("../root.zig").Shell;
const Sidebar = @import("dock.zig").Sidebar;

pub fn width(s: *const Shell, c: *const ui.Context) f32 {
    if (!s.workspace.editor_settings.flag(.activity_bar_show, null)) return 0;
    return @max(42, iconSize(s, c) + 16);
}

pub fn onRight(s: *const Shell) bool {
    return s.workspace.editor_settings.choice(enum { left, right }, .activity_bar_position, null) == .right;
}

fn iconSize(s: *const Shell, c: *const ui.Context) f32 {
    const override = s.workspace.editor_settings.number(.activity_bar_icon_size, null);
    return if (override > 0) override else c.theme.controls.icon_size;
}

pub fn draw(s: *Shell, c: *ui.Context, rail_width: f32) ui.Id {
    if (rail_width == 0) {
        s.settings_menu.open = false;
        return 0;
    }
    const th = c.theme;
    const rail = ui.div(c).w(rail_width).hFull().shrink(0).py(th.controls.inset)
        .gap(2 * th.controls.inset).itemsCenter().clip().bg(th.title_background orelse th.surface);
    defer rail.end();
    const side = rail_width - 8;
    const icon_size = iconSize(s, c);
    sidebarButton(s, c, .project, side, icon_size);
    if (s.workspace.editor_settings.flag(.search_panel_button, null) and ui.iconButton(c, "search-panel", s.locale.text(.search_panel), .search, .{
        .size = side,
        .icon_size = icon_size,
        .selected = s.panelSelected(.search),
        .disabled = s.workspace.status != .ready,
    }).clicked) s.toggleSidebar(.search);
    const prefs = &s.workspace.editor_settings;
    if (!prefs.flag(.git_disable_git, null) and prefs.flag(.git_panel_button, null)) {
        if (ui.iconButton(c, "git", s.locale.text(.git_panel), .git_branch, .{
            .size = side,
            .icon_size = icon_size,
            .selected = s.panelSelected(.git),
            .disabled = s.workspace.status != .ready,
        }).clicked) s.toggleSidebar(.git);
    }
    if (prefs.flag(.outline_panel_button, null) and ui.iconButton(c, "outline-panel", s.locale.text(.outline_panel), .file, .{
        .size = side,
        .icon_size = icon_size,
        .selected = s.panelSelected(.outline),
        .disabled = s.settingsOpen() or s.menu.open,
        .svg = if (s.activity_icons) |cache| .{ .cache = cache, .source = @embedFile("../activity_icons/activity_outline.svg") } else null,
    }).clicked) s.toggleSidebar(.outline);
    if (prefs.flag(.debugger_button, null) and ui.iconButton(c, "debugger-panel", s.locale.text(.debugger_panel), .bolt, .{
        .size = side,
        .icon_size = icon_size,
        .selected = s.panelSelected(.debugger),
        .disabled = s.settingsOpen() or s.menu.open,
        .svg = if (s.activity_icons) |cache| .{ .cache = cache, .source = @embedFile("../activity_icons/activity_debug.svg") } else null,
    }).clicked) s.toggleSidebar(.debugger);
    if (s.conversation != null) {
        if (s.agent_chat_enabled) sidebarButton(s, c, .conversations, side, icon_size);
    } else {
        if (ui.iconButton(c, "right", s.locale.text(.chat), .chat, .{
            .size = side,
            .icon_size = icon_size,
            .selected = s.right.open,
        }).clicked) s.right.open = !s.right.open;
        if (ui.iconButton(c, "bottom", s.locale.text(.output), .terminal, .{
            .size = side,
            .icon_size = icon_size,
            .selected = s.bottom.open,
        }).clicked) s.toggleOutput(c);
    }
    const blocked = s.menu.open or s.center.split_menu or s.settingsOpen();
    if (s.general.accessible_mode) {
        if (ui.iconButton(c, "navigate-file", s.locale.text(.go_to_file), .search, .{
            .size = side,
            .icon_size = icon_size,
            .disabled = blocked or s.workspace.status != .ready,
        }).clicked) s.dispatchCommand(c, .go_to_file);
        if (ui.iconButton(c, "show-selected-file", s.locale.text(.reveal_file), .file, .{
            .size = side,
            .icon_size = icon_size,
            .disabled = blocked or !s.workspace.canRevealSelection(),
        }).clicked) s.dispatchCommand(c, .reveal_file);
    }
    ui.spacer(c);
    const manage = ui.iconButton(c, "manage", s.locale.text(.manage), .gear, .{
        .size = side,
        .icon_size = icon_size,
        .disabled = blocked,
        .svg = if (s.activity_icons) |cache| .{
            .cache = cache,
            .source = @embedFile("../activity_icons/activity_settings.svg"),
        } else null,
    });
    if (manage.clicked) s.settings_menu.open = true;
    return manage.id;
}

fn sidebarButton(s: *Shell, c: *ui.Context, sidebar: Sidebar, side: f32, icon_size: f32) void {
    const project = sidebar == .project;
    const selected = s.panelSelected(sidebar);
    if (ui.iconButton(c, @tagName(sidebar), s.locale.text(if (project) .explorer else .chat), if (project) .file else .chat, .{
        .size = side,
        .icon_size = icon_size,
        .selected = selected,
        .svg = if (s.activity_icons) |cache| .{ .cache = cache, .source = if (project)
            @embedFile("../activity_icons/activity_explorer.svg")
        else
            @embedFile("../activity_icons/tabler_cat.svg") } else null,
    }).clicked) s.toggleSidebar(sidebar);
}
