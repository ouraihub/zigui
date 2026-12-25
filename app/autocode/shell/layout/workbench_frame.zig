//! Workbench frame composition, keyboard routing and modal focus restoration.
const ui = @import("zigui_ui");
const Shell = @import("../root.zig").Shell;
const nav = @import("../navigation/navigation.zig");
const dock = @import("dock.zig");
const path_dialog = @import("../workspace/path_dialog.zig");

/// True while a menu, picker or dialog owns keyboard input.
pub fn settingsOpen(s: *const Shell) bool {
    const definition_picker = if (s.workspace.definition_results) |*result|
        result.open and result.mode == .picker
    else
        false;
    return s.theme_picker.open or s.icon_picker.open or
        (s.active_tab == .keymap and s.keymap.editing) or
        s.settings_file.confirm != null or s.settings_menu.open or
        (s.preferences.open and !s.preferences.detached) or s.navigation.open or
        s.title_worktrees.open or
        (s.debugger.open and (s.debugger.setup or s.debugger.picker)) or
        s.embedded_tasks.open or s.document_nav.open or s.path_dialog_open or
        s.git_diff.open or s.git_history.open or s.git_actions.review or
        s.security.prompt.kind != null or s.git_remote.menu_open or
        s.git_remote.review != null or s.git_remote.prompt != null or definition_picker;
}

/// Draw once on the UI thread. Commands take effect in their original event phase.
pub fn draw(s: *Shell, c: *ui.Context) void {
    // The dialog dismissal requests a rebuild. Only now have layout and paint
    // finished borrowing the old session's title and transcript.
    if (s.conversation) |chat| {
        if (chat.history_ui.delete_request) |index| {
            chat.history_ui.delete_request = null;
            s.deleteConversation(c, index);
        }
    }
    s.workspace.edit_field_id = 0;
    s.workspace.edit_composing = false;
    if (s.security.prompt.open and ownsPrompt(s) and c.input.preedit == null and
        c.input.ime_commit == null and c.input.keyPressed(.escape, .{}))
    {
        s.security.prompt.cancel();
        c.input.clearEvents();
    }
    const menu_was_open = s.menu.open;
    const settings_were_open = settingsOpen(s);
    const chat_menu_open = if (s.conversation) |chat|
        chat.sidebar_menu or chat.central_menu or chat.model_popup.open or chat.history_ui.open()
    else
        false;
    const capturing = s.active_tab == .keymap and c.focus != 0 and c.focus == s.keymap.capture_focus;
    const title_blocked = s.center.split_menu or settings_were_open or chat_menu_open or capturing;
    if (@import("workbench_title.zig").draw(s, c, nav.enabled(s), title_blocked)) |cmd|
        s.dispatchCommand(c, cmd);
    const blocked = menu_was_open or s.menu.open or s.center.split_menu or settings_were_open or
        settingsOpen(s) or chat_menu_open or c.keyboard_target != 0 or
        capturing or (c.focus != 0 and c.focus == s.terminal_focus);
    const text_field = c.focus != 0 and c.focus == s.text_field_focus;
    if (s.menu.shortcut(c, blocked, text_field)) |cmd| s.dispatchCommand(c, cmd);
    ui.divider(c);
    const manage_anchor = dock.drawBody(s, c);
    if (s.workspace.toolbar_result.command) |command| {
        s.workspace.toolbar_result.command = null;
        s.dispatchCommand(c, command);
    }
    ui.divider(c);
    @import("workbench_status.zig").draw(s, c);
    s.center.observe(s, c);
    drawOverlays(s, c, manage_anchor);
    if ((menu_was_open or settings_were_open) and !s.menu.open and !settingsOpen(s) and
        !c.hasNode(c.focus))
    {
        s.focus_request = .center;
        c.changed = true;
    }
    s.text_field_focus = 0;
    if (c.seen.get(c.focus)) |index| switch (c.node(index).semantic) {
        .textbox => |field| if (!field.read_only) {
            s.text_field_focus = c.focus;
        },
        else => {},
    };
}

fn ownsPrompt(s: *const Shell) bool {
    return !s.preferences.detached or s.security.prompt.kind != .blanket;
}

fn drawOverlays(s: *Shell, c: *ui.Context, manage_anchor: ui.Id) void {
    if (s.settings_menu.draw(c, s, manage_anchor)) |cmd| s.dispatchCommand(c, cmd);
    s.theme_picker.draw(c, s.locale);
    s.icon_picker.draw(c, s.locale);
    if (s.active_tab == .keymap) s.keymap.drawEditor(c, s.locale, s.menu.bindings);
    s.preferences.draw(c, s.locale, s.theme_picker.choice, s.theme_picker.confirmedName());
    const choice = s.navigation.draw(c, s.locale, &s.workspace, nav.enabled(s), s.recent_projects);
    if (choice) |picked| switch (picked) {
        .file => |file| {
            s.workspace.open_request = file.path;
            s.workspace.open_source = .finder;
            s.preview_position = file.position;
        },
        .recent => |path| s.recent_request = path,
        .command => |cmd| s.dispatchCommand(c, cmd),
        .hit => |hit| s.navigation.picked_hit = hit,
    };
    s.title_worktrees.draw(c, s.locale);
    if (s.active_tab != .workspace) s.document_nav.open = false;
    s.document_nav.draw(c, s.locale, &s.workspace);
    s.debugger.schedule(c);
    s.debugger.drawDialogs(c, s.locale);
    s.embedded_tasks.draw(c, s.locale);
    path_dialog.draw(
        c,
        s.locale,
        s.path_dialog_kind,
        &s.path_dialog_open,
        &s.path_dialog_value,
        &s.path_dialog_submit,
        &s.path_dialog_failed,
    );
    drawGitDialogs(s, c);
    if (ownsPrompt(s)) s.security.prompt.draw(c, s.locale);
    s.settings_file.drawConfirm(s, c);
}

fn drawGitDialogs(s: *Shell, c: *ui.Context) void {
    const trusted = s.security.mode == .trusted or s.security.mode == .blanket;
    const prefs = &s.workspace.editor_settings;
    const panel = if (s.git_panel) |*result| result else null;
    s.git_diff.draw(c, s.locale, prefs, panel, &s.git_actions, trusted);
    s.git_actions.drawReview(c, s.locale, prefs, panel);
    if (!trusted) {
        s.git_history.open = false;
        s.git_history_list.open = null;
    }
    @import("../git/git_commit_diff.zig").draw(&s.git_history_list, c, s.locale, prefs, s.git_avatars);
    s.git_remote.drawDialogs(c, s.locale, trusted);
    s.git_history.draw(
        c,
        s.locale,
        prefs,
        if (s.git_history_data) |*result| result else null,
        s.workspace.currentBlame(),
        s.git_avatars,
    );
}
