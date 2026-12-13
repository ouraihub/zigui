//! The menu, key bindings and command palette all run through the same availability gate.
const ui = @import("zigui_ui");
const Shell = @import("../root.zig").Shell;
const Command = @import("app_menu.zig").Command;
const nav = @import("../navigation/navigation.zig");
const panel_dock = @import("../layout/panel_dock.zig");

/// Apply an enabled command on the UI thread, leaving host operations as requests.
pub fn dispatch(s: *Shell, c: *ui.Context, cmd: Command) void {
    if (!nav.enabled(s).contains(cmd)) return;
    switch (cmd) {
        .quit, .close_window => c.request(.close),
        .open_file => s.open_location = .file,
        .open_folder => s.open_location = .folder,
        .save_as => s.open_location = .save_as,
        .close_project => s.open_location = .close_project,
        .close_editor => s.closeActive(c),
        .sidebar => s.toggleSidebar(s.left.active),
        .debugger_panel => s.panels.focus_toggle = .debugger,
        .embedded_tasks => s.embedded_tasks.open = true,
        .outline_panel => s.panels.focus_toggle = .outline,
        .git_panel => if (!s.workspace.editor_settings.flag(.git_disable_git, null)) {
            s.panels.focus_toggle = .git;
        },
        .terminal => s.toggleTerminal(c),
        .minimize => c.request(.minimize),
        .maximize_restore => c.request(.toggle_maximize),
        .select_theme => s.theme_picker.open = true,
        .select_icon_theme => s.icon_picker.open = true,
        .view_keymap => s.showKeymap(),
        .open_settings => s.preferences.show(.appearance),
        .open_coding_partners => s.preferences.show(.partners),
        .open_model_services => s.preferences.show(.services),
        .open_extensions => s.showExtensions(),
        .project_panel => s.panels.focus_toggle = .project,
        .go_back => s.center.step(s, false),
        .go_forward => s.center.step(s, true),
        .go_to_file => s.navigation.openFor(.files),
        .command_palette => s.navigation.openFor(.commands),
        .find_project => {
            s.center.zoomed = false;
            panel_dock.show(s, .search);
            c.changed = true;
        },
        .find_document => s.document_nav.openFor(.find),
        .go_to_line => s.document_nav.openFor(.line),
        .open_recent => s.navigation.openFor(.recent),
        .centered_layout => {
            s.centered_layout = !s.centered_layout;
            c.changed = true;
        },
        .reveal_file => if (s.workspace.revealSelection(c.gpa)) {
            s.center.zoomed = false;
            s.showProjectSidebar();
            s.focus_request = null;
            c.changed = true;
        },
        .copy_relative_path => if (s.workspace.selection) |path| {
            const copied = if (c.clipboard) |clipboard| clipboard.write(path) else false;
            s.path_notice = if (copied) .relative_path_copied else .relative_path_copy_failed;
            c.changed = true;
        },
        .zoom_in => s.preferences.requested = .{ .zoom = .in },
        .zoom_out => s.preferences.requested = .{ .zoom = .out },
        .reset_zoom => s.preferences.requested = .{ .zoom = .reset },
        .reset_all_zoom => s.preferences.requested = .{ .zoom = .reset_all },
    }
}
