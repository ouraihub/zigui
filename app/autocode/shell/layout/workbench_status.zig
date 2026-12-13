//! Status indicators and actions for the live workbench.
const std = @import("std");
const ui = @import("zigui_ui");
const Shell = @import("../root.zig").Shell;
const Message = @import("autocode_i18n").Message;
const tr = @import("../settings/settings_content.zig").localized;

pub fn draw(s: *Shell, c: *ui.Context) void {
    const th = c.theme;
    const m = th.controls;
    const prefs = &s.workspace.editor_settings;
    const h = @import("dock.zig").status_height;
    const bar = ui.div(c).row().wFull().h(h).shrink(0).px(m.gap).gap(m.gap).itemsCenter().bg(th.title_background orelse th.surface).clip();
    defer bar.end();
    const doc = s.active_tab == .workspace and s.workspace.selection != null;
    if (prefs.flag(.project_panel_button, null) and ui.iconButton(c, "status-project", s.locale.text(.project_panel), .folder, .{ .size = h - 2 }).clicked)
        s.dispatchCommand(c, .project_panel);
    const status: ?Message = s.path_notice orelse if (s.open_failed) Message.open_location_failed else if (doc and (s.workspace.edit == null or s.workspace.edit_read_only or s.workspace.masked)) .status_read_only else if (s.conversation != null) .status_workspace else null;
    if (status) |label| labelText(c, s.locale.text(label));
    s.security.status(c, s.locale);
    if (doc and !s.workspace.masked and !s.workspace.edit_private) @import("../editor/language_service.zig").drawStatus(&s.workspace.lsp, c, s.locale);
    if (doc and s.workspace.edit_field_id != 0 and c.focus == s.workspace.edit_field_id) if (s.workspace.edit) |edit| {
        const blame = s.workspace.currentBlame();
        if (s.workspace.git_inline.status(c, s.locale, prefs, edit, blame)) |label| labelText(c, label);
    };
    if (s.security.mode == .trusted or s.security.mode == .blanket) schedule(c, 1000);
    if (s.workspace.autosave_wait) |delay| schedule(c, delay);
    if (s.workspace.syntax_wait) |delay| schedule(c, delay);
    if (s.workspace.lsp.wake_after_ms) |delay| schedule(c, delay);
    ui.spacer(c);
    if (doc) {
        if (prefs.flag(.status_bar_show_active_file, null)) labelText(c, std.Io.Dir.path.basename(s.workspace.selection.?));
        if (prefs.flag(.status_bar_active_language_button, null)) if (s.workspace.language_name) |language| {
            if (button(c, "status-language", language)) s.preferences.configureLanguage(language);
        };
        if (!s.workspace.masked and s.workspace.preview == .lines) {
            if (prefs.choice(enum { enabled, disabled, non_utf8 }, .status_bar_active_encoding_button, null) == .enabled)
                labelText(c, "UTF-8");
            if (prefs.flag(.status_bar_line_endings_button, null)) labelText(c, if (s.workspace.crlf) "CRLF" else "LF");
        }
        if (prefs.flag(.status_bar_cursor_position_button, null)) if (s.workspace.edit) |edit| {
            if (!s.workspace.masked and s.workspace.view_revision == edit.revision) {
                const prefix = edit.text()[0..@min(edit.text().len, s.workspace.view_state.selection.end)];
                const first = if (std.mem.lastIndexOfScalar(u8, prefix, '\n')) |at| at + 1 else 0;
                const col = std.unicode.utf8CountCodepoints(prefix[first..]) catch 0;
                const text = c.alloc().print("{d}:{d}", .{ std.mem.count(u8, prefix, "\n") + 1, col + 1 }) catch "";
                if (button(c, "status-cursor", text)) s.dispatchCommand(c, .go_to_line);
            }
        };
    }
    if (prefs.flag(.diagnostics_button, null) and doc and !s.workspace.masked and
        !s.workspace.edit_private and s.workspace.lsp.diagnostic_lines.len != 0)
    {
        const count = c.alloc().print("{s} {d}", .{ tr(s.locale, "Diagnostics", "诊断"), s.workspace.lsp.diagnostic_lines.len }) catch "";
        if (button(c, "status-diagnostics", count)) s.workspace.jumpTo(s.workspace.lsp.diagnostic_lines[0].line, 0);
    }
    if (prefs.flag(.outline_panel_button, null) and !prefs.flag(.activity_bar_show, null)) panelButton(s, c, .outline_panel, "status-outline", .file, s.panelSelected(.outline), h);
    if (!prefs.flag(.git_disable_git, null) and prefs.flag(.git_panel_button, null)) {
        if (!prefs.flag(.activity_bar_show, null)) panelButton(s, c, .git_panel, "status-git", .git_branch, s.panelSelected(.git), h);
        if (@import("../git/git_panel.zig").count(prefs, if (s.git_panel) |*result| result else null)) |count| {
            ui.textf(c, .{ .size = th.font_size * 0.78, .color = th.muted }, "{d}", .{count});
        }
    }
    if (prefs.flag(.debugger_button, null) and !prefs.flag(.activity_bar_show, null)) panelButton(s, c, .debugger_panel, "status-debugger", .bolt, s.panelSelected(.debugger), h);
    if (s.terminal != null and prefs.flag(.terminal_button, null)) {
        if (ui.iconButton(c, "status-terminal", s.locale.text(.terminal), .terminal, .{ .size = h - 2, .selected = !s.center.zoomed and s.terminalOpen() }).clicked) s.toggleTerminal(c);
        if (prefs.flag(.terminal_show_count_badge, null) and s.terminal_tabs.len != 0) {
            const count = c.alloc().print("{d}", .{s.terminal_tabs.len}) catch @panic("terminal count");
            labelText(c, count);
        }
    }
}

fn panelButton(s: *Shell, c: *ui.Context, command: @import("../root.zig").Command, key: []const u8, icon: ui.Icon, selected: bool, height: f32) void {
    if (ui.iconButton(c, key, s.locale.text(command.label()), icon, .{ .size = height - 2, .selected = selected }).clicked)
        s.dispatchCommand(c, command);
}

fn schedule(c: *ui.Context, delay: u32) void {
    c.frame_after_ms = @min(c.frame_after_ms orelse delay, delay);
}

fn labelText(c: *ui.Context, text: []const u8) void {
    ui.text(c, text, .{ .size = c.theme.font_size * 0.78, .color = c.theme.muted, .truncate = true });
}

fn button(c: *ui.Context, key: []const u8, text: []const u8) bool {
    return ui.button(c, text, .{ .key = key, .variant = .ghost, .height = 23, .truncate = true }).clicked;
}
