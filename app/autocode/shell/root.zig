//! Workbench shell state, command dispatch, and focus routing.
const std = @import("std");
const ui = @import("zigui_ui");
const i18n = @import("autocode_i18n");
const Locale = i18n.Locale;
const Message = i18n.Message;
const app_menu = @import("app_menu.zig");
const central = @import("center.zig");
const dock = @import("dock.zig");
const theme_picker = @import("theme_picker.zig");
const settings_menu = @import("settings_menu.zig");
const settings_page = @import("settings_page.zig");
const settings = @import("autocode_settings_contract");
const nav = @import("navigation.zig");
const document_nav = @import("document_nav.zig");
pub const WorkspaceSecurity = @import("workspace_security.zig");
pub const SettingsPage = settings_page.Page;
pub const ModelServices = settings_page.ModelServices;
pub const CodingPartnerProvider = @import("coding_partners.zig").Provider;
pub const extensions_page = @import("extensions_page.zig");
pub const Workspace = @import("workspace.zig").Workspace;
pub const FileIconsProvider = @import("workspace.zig").FileIconsProvider;
pub const Conversation = @import("conversation.zig").Conversation;
pub const TerminalPane = @import("terminal_pane.zig").TerminalPane;
pub const Debugger = @import("debugger_view.zig").State;
/// A zero-based source position for a requested file preview.
pub const PreviewPosition = document_nav.Position;

pub const Tab = central.Tab;
pub const Command = app_menu.Command;
pub const Shortcut = settings.Shortcut;

const Panel = dock.Panel;
const Sidebar = dock.Sidebar;
const LeftDock = dock.LeftDock;
const FocusDestination = enum { sidebar, center };
const TerminalSettings = settings.Terminal;

pub const Shell = struct {
    const General = settings.General;
    pub const OpenKind = enum { file, folder, close_project, save_as };

    left: LeftDock = .{},
    right: Panel = .{ .open = false, .extent = 248 },
    bottom: Panel = .{ .open = false, .extent = 224 },
    terminal_open: bool = false,
    terminal_extents: std.EnumArray(TerminalSettings.Dock, ?f32) = .initFill(null),
    /// Previous layout's terminal focus, used only when its subtree moves.
    terminal_focus: ui.Id = 0,
    terminal_frame_dock: ?TerminalSettings.Dock = null,
    active_tab: Tab = .overview,
    workspace_open: bool = true,
    general: General = .{},
    locale: Locale = .zh_cn,
    workspace: Workspace = .{},
    /// Borrowed for the window lifetime; independent of the active file icon theme.
    activity_icons: ?*ui.SvgCache = null,
    conversation: ?*Conversation = null,
    terminal: ?*TerminalPane = null,
    focus_request: ?FocusDestination = null,
    project_name: ?[]const u8 = null,
    security: WorkspaceSecurity.State = .{},
    debugger: Debugger = .{},
    menu: app_menu.Menu = .{},
    text_field_focus: ui.Id = 0,
    project_focus_toggle: bool = false,
    center: central.Center = .{},
    theme_picker: theme_picker.Picker = .{},
    icon_picker: theme_picker.Picker = .{ .kind = .icons, .configured_name = "" },
    settings_menu: settings_menu.Menu = .{},
    preferences: settings_page.Page = .{},
    extensions: extensions_page.Page = .{},
    extensions_open: bool = false,
    navigation: nav.Picker = .{},
    document_nav: document_nav.Panel = .{},
    recent_projects: []const []const u8 = &.{},
    recent_request: ?[]const u8 = null,
    preview_position: ?PreviewPosition = null,
    path_notice: ?Message = null,
    open_location: ?OpenKind = null,
    open_failed: bool = false,
    path_dialog_open: bool = false,
    path_dialog_kind: OpenKind = .file,
    path_dialog_value: ?ui.EditBuffer = null,
    path_dialog_submit: bool = false,
    path_dialog_failed: bool = false,

    /// Starts in the conversation workspace, with files available from the activity rail.
    pub fn showConversationWorkspace(s: *Shell, chat: *Conversation, terminal: *TerminalPane) void {
        s.conversation = chat;
        s.terminal = terminal;
        s.left.panel.open = true;
        s.left.active = .conversations;
        s.active_tab = .chat;
        s.workspace_open = false;
    }

    /// Reveals the document tab after a file selection.
    pub fn revealWorkspace(s: *Shell) void {
        s.workspace_open = true;
        s.active_tab = .workspace;
        s.focus_request = .center;
    }

    /// Closes the current preview tab without closing the project tree.
    pub fn hideWorkspace(s: *Shell) void {
        s.workspace.clearDefinitionResults();
        s.workspace_open = false;
        s.center.split = null;
        if (s.active_tab == .workspace) s.active_tab = if (s.conversation != null) .chat else .overview;
        s.focus_request = .center;
    }

    pub fn canCloseActive(s: *const Shell) bool {
        return (s.active_tab == .workspace and s.workspace_open) or
            (s.active_tab == .extensions and s.extensions_open) or
            (!s.workspace_open and !s.extensions_open and s.closeEmptyWindow());
    }

    fn closeEmptyWindow(s: *const Shell) bool {
        return switch (s.general.when_closing_with_no_tabs) {
            .keep_window_open => false,
            .platform_default => @import("builtin").os.tag == .windows,
            .close_window => true,
        };
    }

    pub fn hideExtensions(s: *Shell) void {
        s.extensions_open = false;
        if (s.active_tab == .extensions) s.active_tab = if (s.conversation != null) .chat else .overview;
        s.focus_request = .center;
    }

    /// Closes the selected item. Chat and Overview are destinations, not closeable tabs.
    pub fn closeActive(s: *Shell, c: *ui.Context) void {
        switch (s.active_tab) {
            .workspace => if (s.workspace_open) {
                s.hideWorkspace();
                c.changed = true;
                return;
            },
            .extensions => if (s.extensions_open) {
                s.hideExtensions();
                c.changed = true;
                return;
            },
            .overview, .chat => {},
        }
        if (!s.workspace_open and !s.extensions_open and s.closeEmptyWindow()) c.request(.close);
    }

    /// Installs the host's borrowed keymap snapshot, independently of the viewer.
    pub fn setKeymap(s: *Shell, bindings: []const settings.Binding) void {
        s.menu.setKeymap(bindings);
    }

    pub fn deinit(s: *Shell, gpa: std.mem.Allocator) void {
        s.center.deinit(gpa);
        s.workspace.deinit(gpa);
        s.theme_picker.deinit();
        s.icon_picker.deinit();
        s.extensions.deinit();
        s.settings_menu.editor.deinit();
        s.preferences.deinit();
        s.navigation.deinit();
        s.document_nav.deinit();
        s.debugger.deinit();
        if (s.path_dialog_value) |*value| value.deinit();
    }

    /// Shows the extension page as a central tab, reusing it when already open.
    pub fn showExtensions(s: *Shell) void {
        s.extensions_open = true;
        s.active_tab = .extensions;
        s.center.split = null;
        s.focus_request = .center;
    }

    /// Opens the left dock on the project tree without moving focus; used by captures.
    pub fn showProjectSidebar(s: *Shell) void {
        s.left.active = .project;
        s.left.panel.open = true;
    }

    /// True while the management menu or a settings dialog owns focus.
    pub fn settingsOpen(s: *const Shell) bool {
        return s.theme_picker.open or s.icon_picker.open or s.settings_menu.keymap_open or
            s.settings_menu.open or (s.preferences.open and !s.preferences.detached) or s.navigation.open or
            s.document_nav.open or s.path_dialog_open or s.security.prompt.kind != null or
            (if (s.workspace.definition_results) |result| result.open and result.mode == .picker else false);
    }

    /// Draws the workspace. Dock preferences are retained across resize and hide/show.
    pub fn view(s: *Shell, c: *ui.Context) void {
        s.workspace.edit_field_id = 0;
        s.workspace.edit_composing = false;
        const th = c.theme;
        const m = th.controls;
        if (s.security.prompt.open and (!s.preferences.detached or s.security.prompt.kind != .blanket) and
            c.input.preedit == null and c.input.ime_commit == null and c.input.keyPressed(.escape, .{}))
        {
            s.security.prompt.cancel();
            c.input.clearEvents();
        }
        const title = if (s.project_name) |name|
            c.alloc().print("Autocode  /  {s}", .{name}) catch
                @panic("workbench caption: out of memory")
        else
            "Autocode";
        const menu_was_open = s.menu.open;
        const settings_were_open = s.settingsOpen();
        const chat_menu_open = if (s.conversation) |chat|
            chat.sidebar_menu or chat.central_menu or chat.model_popup.open
        else
            false;
        if (s.menu.draw(
            c,
            s.locale,
            title,
            dock.caption_height,
            !s.center.zoomed and s.left.panel.open,
            !s.center.zoomed and s.terminalOpen(),
            nav.enabled(s),
            s.center.split_menu or s.settingsOpen() or chat_menu_open,
        )) |cmd| {
            s.dispatchMenu(c, cmd);
        }
        const blocked = menu_was_open or s.menu.open or s.center.split_menu or settings_were_open or
            s.settingsOpen() or chat_menu_open or s.debugger.open or c.keyboard_target != 0 or
            (c.focus != 0 and c.focus == s.terminal_focus);
        const text_field = c.focus != 0 and c.focus == s.text_field_focus;
        if (s.menu.shortcut(c, blocked, text_field)) |cmd| s.dispatchMenu(c, cmd);
        ui.divider(c);
        const manage_anchor = dock.drawBody(s, c);
        if (s.workspace.toolbar_result.command) |command| {
            s.workspace.toolbar_result.command = null;
            s.dispatchMenu(c, command);
        }
        ui.divider(c);
        const status = ui.div(c).row().wFull().h(dock.status_height).shrink(0).px(m.gap).gap(m.gap)
            .itemsCenter().bg(th.title_background orelse th.surface).clip();
        defer status.end();
        const document_active = s.active_tab == .workspace and s.workspace.selection != null;
        const status_label: ?Message = if (s.path_notice) |notice| notice else if (s.open_failed)
            .open_location_failed
        else if (document_active and (s.workspace.edit == null or s.workspace.edit_read_only or s.workspace.masked))
            .status_read_only
        else if (s.conversation != null)
            .status_workspace
        else
            null;
        if (status_label) |label| ui.text(c, s.locale.text(label), .{ .size = th.font_size * 0.78, .color = th.muted });
        s.security.status(c, s.locale);
        if (document_active and !s.workspace.masked and !s.workspace.edit_private)
            @import("language_service.zig").drawStatus(&s.workspace.lsp, c, s.locale);
        if (s.security.mode == .trusted or s.security.mode == .blanket)
            c.frame_after_ms = @min(c.frame_after_ms orelse 1000, 1000);
        if (s.workspace.autosave_wait) |delay| c.frame_after_ms = @min(c.frame_after_ms orelse delay, delay);
        if (s.workspace.syntax_wait) |delay| c.frame_after_ms = @min(c.frame_after_ms orelse delay, delay);
        if (s.workspace.lsp.wake_after_ms) |delay| c.frame_after_ms = @min(c.frame_after_ms orelse delay, delay);
        ui.spacer(c);
        if (document_active) if (s.workspace.language_name) |language| {
            ui.text(c, language, .{ .size = th.font_size * 0.78, .color = th.muted });
        };
        if (s.terminal != null) {
            if (ui.iconButton(c, "status-terminal", s.locale.text(.terminal), .terminal, .{
                .size = dock.status_height - 2,
                .selected = !s.center.zoomed and s.terminalOpen(),
            }).clicked) s.toggleTerminal(c);
        }
        s.center.observe(s, c);
        if (s.settings_menu.draw(c, s.locale, manage_anchor)) |cmd| s.dispatchMenu(c, cmd);
        s.theme_picker.draw(c, s.locale);
        s.icon_picker.draw(c, s.locale);
        s.settings_menu.drawKeymap(c, s.locale);
        s.preferences.draw(c, s.locale, s.theme_picker.choice, s.theme_picker.confirmedName());
        const choice = s.navigation.draw(c, s.locale, &s.workspace, nav.enabled(s), s.recent_projects);
        if (choice) |picked| switch (picked) {
            .file => |file| {
                s.workspace.open_request = file.path;
                s.preview_position = file.position;
            },
            .recent => |path| s.recent_request = path,
            .command => |cmd| s.dispatchMenu(c, cmd),
            .hit => |hit| s.navigation.picked_hit = hit,
        };
        if (s.active_tab != .workspace) s.document_nav.open = false;
        s.document_nav.draw(c, s.locale, &s.workspace);
        s.debugger.draw(c, s.locale);
        s.drawPathDialog(c);
        if (!s.preferences.detached or s.security.prompt.kind != .blanket)
            s.security.prompt.draw(c, s.locale);
        if ((menu_was_open or settings_were_open) and !s.menu.open and !s.settingsOpen() and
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

    pub fn showPathDialog(s: *Shell, kind: OpenKind) void {
        if (s.path_dialog_value) |*value| value.deinit();
        s.path_dialog_value = null;
        s.path_dialog_kind = kind;
        s.path_dialog_open = true;
        s.path_dialog_submit = false;
        s.path_dialog_failed = false;
    }

    fn drawPathDialog(s: *Shell, c: *ui.Context) void {
        const m = c.theme.controls;
        const line = c.text.lineHeight(.{ .size = c.theme.font_size });
        const dialog = ui.dialog(c, "open-location-path", &s.path_dialog_open, .{
            .w = @min(c.size.w, 620),
            .h = @min(c.size.h, 5 * line + 2 * m.button_pad_y + 8 * m.gap),
        }) orelse {
            if (s.path_dialog_value) |*value| value.deinit();
            s.path_dialog_value = null;
            return;
        };
        defer dialog.end();
        const folder = s.path_dialog_kind == .folder;
        const saving = s.path_dialog_kind == .save_as;
        const title = s.locale.text(if (saving) .save_as else if (folder) .open_folder else .open_file);
        dialog.setName(title);
        ui.text(c, title, .{ .weight = .semibold });
        const label = switch (s.locale) {
            .en => if (saving) "New file path" else if (folder) "Existing folder path" else "Existing file path",
            .zh_cn => if (saving) "新文件路径" else if (folder) "现有文件夹路径" else "现有文件路径",
        };
        if (s.path_dialog_value == null) {
            s.path_dialog_value = ui.EditBuffer.init(c.gpa);
            s.path_dialog_value.?.max_bytes = std.Io.Dir.max_path_bytes;
            s.path_dialog_value.?.reject_nul = true;
        }
        const field = ui.textField(c, label, &s.path_dialog_value.?, .{ .key = "location-path", .placeholder = label });
        if (c.focus == 0) c.setFocus(c.preferredFocusWithin(dialog.panel.id()) orelse 0);
        if (field.changed) s.path_dialog_failed = false;
        if (s.path_dialog_failed) ui.text(c, s.locale.text(if (saving) .save_as_failed else .open_location_failed), .{ .wrap = true });
        const actions = ui.div(c).row().wFull().itemsCenter().gap(m.gap);
        defer actions.end();
        const submit = ui.button(c, title, .{ .key = "open" });
        const cancel = ui.button(c, if (s.locale == .en) "Cancel" else "取消", .{ .key = "cancel", .variant = .ghost });
        if (cancel.clicked) dialog.dismiss() else if (submit.clicked or field.submitted) s.path_dialog_submit = true;
    }

    /// Runs a menu command as either menu would; used by the release smoke test.
    pub fn dispatchCommand(s: *Shell, c: *ui.Context, cmd: Command) void {
        s.dispatchMenu(c, cmd);
    }

    fn dispatchMenu(s: *Shell, c: *ui.Context, cmd: Command) void {
        if (!nav.enabled(s).contains(cmd)) return;
        switch (cmd) {
            .quit, .close_window => c.request(.close),
            .open_file => s.open_location = .file,
            .open_folder => s.open_location = .folder,
            .save_as => s.open_location = .save_as,
            .close_project => s.open_location = .close_project,
            .close_editor => s.closeActive(c),
            .sidebar => s.toggleSidebar(s.left.active),
            .debugger_panel => s.debugger.open = true,
            .terminal => s.toggleTerminal(c),
            .minimize => c.request(.minimize),
            .maximize_restore => c.request(.toggle_maximize),
            .select_theme => s.theme_picker.open = true,
            .select_icon_theme => s.icon_picker.open = true,
            .view_keymap => s.settings_menu.keymap_open = true,
            .open_settings => s.preferences.show(.appearance),
            .open_coding_partners => s.preferences.show(.partners),
            .open_model_services => s.preferences.show(.services),
            .open_extensions => s.showExtensions(),
            .project_panel => s.project_focus_toggle = true,
            .go_back => s.center.step(s, false),
            .go_forward => s.center.step(s, true),
            .go_to_file => s.navigation.openFor(.files),
            .command_palette => s.navigation.openFor(.commands),
            .find_project => s.navigation.openFor(.project),
            .find_document => s.document_nav.openFor(.find),
            .go_to_line => s.document_nav.openFor(.line),
            .open_recent => s.navigation.openFor(.recent),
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
        }
    }

    /// Replaces borrowed preferences; only a changed default clears its resize overrides.
    pub fn setTerminalPreferences(s: *Shell, prefs: TerminalSettings) void {
        const pane = s.terminal orelse return;
        if (prefs.default_width != pane.prefs.default_width) {
            s.terminal_extents.set(.left, null);
            s.terminal_extents.set(.right, null);
        }
        if (prefs.default_height != pane.prefs.default_height) s.terminal_extents.set(.bottom, null);
        pane.prefs = prefs;
    }

    /// The requested visibility, even when zoom or available space suppresses drawing.
    pub fn terminalOpen(s: *const Shell) bool {
        return if (s.terminal != null) s.terminal_open else s.bottom.open;
    }

    /// Opens the dock and starts its first session, or hides it without stopping the shell.
    pub fn toggleTerminal(s: *Shell, c: *ui.Context) void {
        const terminal = s.terminal orelse return s.toggleOutput(c);
        s.terminal_open = s.center.zoomed or !s.terminal_open;
        s.center.zoomed = false;
        terminal.focus_input = s.terminal_open;
        if (s.terminal_open) {
            s.focus_request = null;
            if (terminal.status == .idle) terminal.status = .starting;
        } else {
            terminal.resetInteraction();
            s.focus_request = .center;
        }
        c.changed = true;
    }

    pub fn toggleOutput(s: *Shell, c: *ui.Context) void {
        s.bottom.open = s.center.zoomed or !s.bottom.open;
        s.center.zoomed = false;
        c.changed = true;
    }

    pub fn toggleSidebar(s: *Shell, sidebar: Sidebar) void {
        if (s.center.zoomed) {
            s.center.zoomed = false;
            s.showSidebar(sidebar);
            return;
        }
        if (s.left.panel.open and s.left.active == sidebar) {
            s.left.panel.open = false;
            s.focus_request = .center;
        } else s.showSidebar(sidebar);
    }

    fn showSidebar(s: *Shell, sidebar: Sidebar) void {
        s.left.active = sidebar;
        s.left.panel.open = true;
        s.focus_request = .sidebar;
    }

    pub fn revealConversation(s: *Shell, c: *ui.Context) void {
        s.active_tab = .chat;
        s.focus_request = .center;
        c.changed = true;
    }

    pub fn updateFocus(s: *Shell, c: *ui.Context, sidebar: ?ui.Id, center: ?ui.Id) void {
        if (s.project_focus_toggle) {
            s.project_focus_toggle = false;
            // Focus shortcuts leave the project tree open on return to the center.
            if (s.left.active == .project and if (sidebar) |id| c.focusWithin(id) else false) {
                s.focus_request = .center;
            } else {
                s.center.zoomed = false;
                s.showSidebar(.project);
                // The sidebar id drawn this frame may belong to another view.
                c.changed = true;
                return;
            }
        }
        if (s.focus_request) |destination| {
            s.focus_request = null;
            const target = if (destination == .sidebar)
                (if (sidebar) |id| c.preferredFocusWithin(id) else null) orelse center
            else
                center;
            c.setFocus(target orelse 0);
        }
    }
};

test {
    _ = @import("sidebar_test.zig");
    _ = @import("app_menu_test.zig");
    _ = @import("center_test.zig");
    _ = @import("extensions_page_test.zig");
    _ = @import("file_icons_test.zig");
    _ = @import("navigation_test.zig");
    _ = @import("root_test.zig");
    _ = @import("editor_assistance.zig");
    _ = @import("editor_completion.zig");
    _ = @import("editor_annotations.zig");
    _ = @import("editor_document_lsp.zig");
    _ = @import("definition_results.zig");
    _ = @import("language_service.zig");
    _ = WorkspaceSecurity;
}

test "close active on Windows closes a tab before honoring the empty-window policy" {
    const t = std.testing;
    var app: Shell = .{ .locale = .en };
    defer app.deinit(t.allocator);
    var tester = try ui.Tester.init(t.allocator, .{});
    defer tester.deinit();
    app.general.when_closing_with_no_tabs = .close_window;
    app.revealWorkspace();
    tester.frame(ui.View.init(&app, Shell.view));
    tester.key(.w, .{ .ctrl = true });
    try t.expect(!app.workspace_open);
    try t.expect(tester.ctx.action == null);
    app.general.when_closing_with_no_tabs = .keep_window_open;
    tester.key(.w, .{ .ctrl = true });
    try t.expect(tester.ctx.action == null);
    app.general.when_closing_with_no_tabs = .platform_default;
    tester.key(.w, .{ .ctrl = true });
    try t.expectEqual(@import("builtin").os.tag == .windows, tester.ctx.action == .close);
}

test "accessible navigation can be invoked with the project dock folded" {
    const t = std.testing;
    var app: Shell = .{ .locale = .en };
    defer app.deinit(t.allocator);
    app.left.panel.open = false;
    app.workspace.status = .ready;
    var tester = try ui.Tester.init(t.allocator, .{});
    defer tester.deinit();
    const view = ui.View.init(&app, Shell.view);
    const name = app.locale.text(.go_to_file);
    tester.frame(view);
    try t.expect(!tester.has(name));
    app.general.accessible_mode = true;
    tester.frame(view);
    const button = try tester.node(name);
    try t.expect(button.focusable and button.rect.w > 0);
    tester.ctx.setFocus(button.id);
    tester.key(.enter, .{});
    try t.expect(app.navigation.open);
}
