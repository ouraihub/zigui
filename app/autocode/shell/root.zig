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
pub const SettingsZoom = settings_page.Zoom;
pub const SettingsDocument = @import("settings_document.zig").State;
pub const ModelServices = settings_page.ModelServices;
pub const CodingPartnerProvider = @import("coding_partners.zig").Provider;
pub const extensions_page = @import("extensions_page.zig");
pub const Workspace = @import("workspace.zig").Workspace;
pub const FileIconsProvider = @import("workspace.zig").FileIconsProvider;
pub const Conversation = @import("conversation.zig").Conversation;
pub const TerminalPane = @import("terminal_pane.zig").TerminalPane;
pub const TerminalTabs = @import("terminal_tabs.zig").State;
pub const Debugger = @import("debugger_view.zig").State;
pub const EmbeddedTasks = @import("embedded_tasks.zig");
pub const GitRemote = @import("git_remote.zig").State;
pub const GitAvatarSource = @import("git_history.zig").AvatarSource;
/// A zero-based source position for a requested file preview.
pub const PreviewPosition = document_nav.Position;
pub const finderIncludesIgnored = nav.finderIncludesIgnored;
pub const navigation_search_options = document_nav.matchOptions;

pub const Tab = central.Tab;
pub const PreviewSource = central.PreviewSource;
pub const Command = app_menu.Command;
pub const Shortcut = settings.Shortcut;

const panel_dock = @import("panel_dock.zig");
const Panel = dock.Panel;
const Sidebar = dock.Sidebar;
const LeftDock = dock.LeftDock;
const FocusDestination = enum { sidebar, center };
const TerminalSettings = settings.Terminal;

pub const Shell = struct {
    const General = settings.General;
    pub const OpenKind = enum { file, folder, close_project, save_as, create_file };

    left: LeftDock = .{},
    right: Panel = .{ .open = false, .extent = 248 },
    bottom: Panel = .{ .open = false, .extent = 224 },
    terminal_open: bool = false,
    terminal_tabs: TerminalTabs = .{},
    terminal_extents: std.EnumArray(TerminalSettings.Dock, ?f32) = .initFill(null),
    /// Previous layout's terminal focus, used only when its subtree moves.
    terminal_focus: ui.Id = 0,
    terminal_frame_dock: ?TerminalSettings.Dock = null,
    terminal_below_debugger: bool = false,
    active_tab: Tab = .overview,
    workspace_open: bool = true,
    general: General = .{},
    native_caption: bool = false,
    locale: Locale = .zh_cn,
    workspace: Workspace = .{},
    /// Borrowed for the window lifetime; independent of the active file icon theme.
    activity_icons: ?*ui.SvgCache = null,
    conversation: ?*Conversation = null,
    agent_chat_enabled: bool = true,
    terminal: ?*TerminalPane = null,
    focus_request: ?FocusDestination = null,
    project_name: ?[]const u8 = null,
    git_branch: ?[]const u8 = null,
    title_worktrees: @import("title_worktrees.zig").Picker = .{},
    git_worktree: ?[]const u8 = null,
    absolute_root: ?[]const u8 = null,
    centered_layout: bool = false,
    security: WorkspaceSecurity.State = .{},
    debugger: Debugger = .{},
    embedded_tasks: EmbeddedTasks.State = .{},
    menu: app_menu.Menu = .{},
    text_field_focus: ui.Id = 0,
    panels: panel_dock.State = .{},
    center: central.Center = .{},
    theme_picker: theme_picker.Picker = .{},
    icon_picker: theme_picker.Picker = .{ .kind = .icons, .configured_name = "" },
    settings_menu: settings_menu.Menu = .{},
    keymap: @import("keymap_editor.zig").Editor = .{},
    keymap_return: Tab = .overview,
    settings_file: SettingsDocument = .{},
    preferences: settings_page.Page = .{},
    extensions: extensions_page.Page = .{},
    extensions_open: bool = false,
    navigation: nav.Picker = .{},
    panel_search: nav.Picker = .{ .mode = .project },
    outline: @import("outline_controls.zig").State = .{},
    git_panel: ?@import("autocode_project_contract").GitPanelResult = null,
    git_diff: @import("git_diff.zig").State = .{},
    git_actions: @import("git_actions.zig").State = .{},
    git_dock: @import("git_dock.zig").State = .{},
    git_remote: @import("git_remote.zig").State = .{},
    git_history: @import("git_history.zig").State = .{},
    git_avatars: ?GitAvatarSource = null,
    git_history_data: ?@import("autocode_project_contract").GitHistory = null,
    git_history_list: @import("git_history_list.zig").State = .{},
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

    pub fn windowTitle(s: *const Shell, buf: []u8) []const u8 {
        return @import("window_title.zig").render(s, buf);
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
        s.center.zoomed = false;
        if (s.active_tab == .workspace) s.active_tab = if (s.hasChatTab()) .chat else if (s.extensions_open) .extensions else if (s.keymap.open) .keymap else .overview;
        s.focus_request = .center;
    }

    pub fn hasChatTab(s: *const Shell) bool {
        const chat = s.conversation orelse return false;
        return s.agent_chat_enabled and chat.sessionAt(chat.active).tab_open;
    }

    pub fn closeConversation(s: *Shell, c: *ui.Context, index: usize) void {
        const chat = s.conversation orelse return;
        const active = chat.active == index;
        chat.closeTab(index);
        if (active and !s.hasChatTab()) {
            s.center.split = null;
            s.center.zoomed = false;
            if (s.active_tab == .chat) s.active_tab = if (s.workspace_open) .workspace else if (s.extensions_open) .extensions else if (s.keymap.open) .keymap else .overview;
        }
        s.focus_request = .center;
        c.changed = true;
    }

    pub fn canCloseActive(s: *const Shell) bool {
        return (s.active_tab == .workspace and s.workspace_open) or
            (s.active_tab == .extensions and s.extensions_open) or
            (s.active_tab == .chat and s.hasChatTab()) or
            (s.active_tab == .keymap and s.keymap.open) or
            (s.active_tab == .settings_file and s.settings_file.buffer != null) or
            (!s.workspace_open and !s.extensions_open and !s.keymap.open and s.settings_file.buffer == null and !s.hasChatTab() and s.closeEmptyWindow());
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
        if (s.active_tab == .extensions) s.active_tab = if (s.hasChatTab()) .chat else if (s.workspace_open) .workspace else if (s.keymap.open) .keymap else .overview;
        s.focus_request = .center;
    }

    pub fn showKeymap(s: *Shell) void {
        if (s.active_tab != .keymap) s.keymap_return = s.active_tab;
        s.keymap.open = true;
        s.active_tab = .keymap;
        s.focus_request = .center;
    }

    pub fn hideKeymap(s: *Shell) void {
        s.keymap.deinit();
        if (s.active_tab != .keymap) return;
        s.active_tab = switch (s.keymap_return) {
            .overview => .overview,
            .workspace => if (s.workspace_open) .workspace else .overview,
            .chat => if (s.hasChatTab()) .chat else .overview,
            .extensions => if (s.extensions_open) .extensions else .overview,
            .keymap => unreachable,
            .settings_file => if (s.settings_file.buffer != null) .settings_file else .overview,
        };
        s.focus_request = .center;
    }

    /// Closes the selected tab before applying the empty-window policy.
    pub fn closeActive(s: *Shell, c: *ui.Context) void {
        switch (s.active_tab) {
            .workspace => if (s.workspace_open) {
                if (!s.center.closeDocument(s, c)) s.hideWorkspace();
                c.changed = true;
                return;
            },
            .extensions => if (s.extensions_open) {
                s.hideExtensions();
                c.changed = true;
                return;
            },
            .keymap => if (s.keymap.open) {
                s.hideKeymap();
                c.changed = true;
                return;
            },
            .settings_file => if (s.settings_file.buffer != null) {
                s.settings_file.requestClose(s, c);
                return;
            },
            .chat => if (s.hasChatTab()) return s.closeConversation(c, s.conversation.?.active),
            .overview => {},
        }
        if (!s.workspace_open and !s.extensions_open and !s.keymap.open and s.settings_file.buffer == null and !s.hasChatTab() and s.closeEmptyWindow()) c.request(.close);
    }

    /// Installs the borrowed effective keymap for dispatch and the editor.
    pub fn setKeymap(s: *Shell, bindings: []const settings.Binding) void {
        s.menu.setKeymap(bindings);
    }

    pub fn deinit(s: *Shell, gpa: std.mem.Allocator) void {
        s.center.deinit(gpa);
        s.workspace.deinit(gpa);
        s.theme_picker.deinit();
        s.icon_picker.deinit();
        s.extensions.deinit();
        s.keymap.deinit();
        s.settings_file.deinit(gpa);
        s.preferences.deinit();
        s.navigation.deinit();
        s.panel_search.deinit();
        s.outline.deinit();
        if (s.git_panel) |*result| result.deinit();
        if (s.git_history_data) |*result| result.deinit();
        s.git_history_list.deinit();
        s.git_remote.deinit();
        s.git_actions.reset();
        s.document_nav.deinit();
        s.debugger.deinit();
        s.embedded_tasks.deinit();
        if (s.path_dialog_value) |*value| value.deinit();
    }

    /// Shows the extension page as a central tab, reusing it when already open.
    pub fn showExtensions(s: *Shell) void {
        s.extensions_open = true;
        s.active_tab = .extensions;
        s.center.split = null;
        s.focus_request = .center;
    }

    /// Reveals project files without changing keyboard focus.
    pub fn showProjectSidebar(s: *Shell) void {
        const focus = s.focus_request;
        panel_dock.show(s, .project);
        s.focus_request = focus;
    }

    pub fn panelSelected(s: *const Shell, kind: Sidebar) bool {
        return panel_dock.selected(s, kind);
    }

    pub fn searchPanelOpen(s: *const Shell) bool {
        return panel_dock.searchVisible(s);
    }

    /// Applies startup visibility without stealing editor or composer focus.
    pub fn showStartupPanel(s: *Shell) void {
        const prefs = &s.workspace.editor_settings;
        if (!prefs.flag(.git_disable_git, null) and prefs.flag(.git_panel_starts_open, null)) {
            const focus = s.focus_request;
            panel_dock.show(s, .git);
            s.focus_request = focus;
        } else if (prefs.flag(.project_panel_starts_open, null)) {
            s.showProjectSidebar();
        } else if (s.left.active != .conversations) {
            panel_dock.close(s);
        }
    }

    /// True while the management menu or a settings dialog owns focus.
    pub fn settingsOpen(s: *const Shell) bool {
        return s.theme_picker.open or s.icon_picker.open or
            (s.active_tab == .keymap and s.keymap.editing) or
            s.settings_file.confirm != null or
            s.settings_menu.open or (s.preferences.open and !s.preferences.detached) or s.navigation.open or
            s.title_worktrees.open or
            (s.debugger.open and (s.debugger.setup or s.debugger.picker)) or
            s.embedded_tasks.open or
            s.document_nav.open or s.path_dialog_open or s.git_diff.open or s.git_history.open or s.git_actions.review or s.security.prompt.kind != null or
            s.git_remote.menu_open or s.git_remote.review != null or s.git_remote.prompt != null or
            (if (s.workspace.definition_results) |result| result.open and result.mode == .picker else false);
    }

    /// Draws the workspace. Dock preferences are retained across resize and hide/show.
    pub fn view(s: *Shell, c: *ui.Context) void {
        s.workspace.edit_field_id = 0;
        s.workspace.edit_composing = false;
        if (s.security.prompt.open and (!s.preferences.detached or s.security.prompt.kind != .blanket) and
            c.input.preedit == null and c.input.ime_commit == null and c.input.keyPressed(.escape, .{}))
        {
            s.security.prompt.cancel();
            c.input.clearEvents();
        }
        const menu_was_open = s.menu.open;
        const settings_were_open = s.settingsOpen();
        const chat_menu_open = if (s.conversation) |chat|
            chat.sidebar_menu or chat.central_menu or chat.model_popup.open or chat.history_ui.open()
        else
            false;
        const capturing = s.active_tab == .keymap and c.focus != 0 and c.focus == s.keymap.capture_focus;
        if (@import("workbench_title.zig").draw(s, c, nav.enabled(s), s.center.split_menu or s.settingsOpen() or chat_menu_open or capturing)) |cmd|
            s.dispatchMenu(c, cmd);
        const blocked = menu_was_open or s.menu.open or s.center.split_menu or settings_were_open or
            s.settingsOpen() or chat_menu_open or c.keyboard_target != 0 or
            capturing or (c.focus != 0 and c.focus == s.terminal_focus);
        const text_field = c.focus != 0 and c.focus == s.text_field_focus;
        if (s.menu.shortcut(c, blocked, text_field)) |cmd| s.dispatchMenu(c, cmd);
        ui.divider(c);
        const manage_anchor = dock.drawBody(s, c);
        if (s.workspace.toolbar_result.command) |command| {
            s.workspace.toolbar_result.command = null;
            s.dispatchMenu(c, command);
        }
        ui.divider(c);
        @import("workbench_status.zig").draw(s, c);
        s.center.observe(s, c);
        if (s.settings_menu.draw(c, s, manage_anchor)) |cmd| s.dispatchMenu(c, cmd);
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
            .command => |cmd| s.dispatchMenu(c, cmd),
            .hit => |hit| s.navigation.picked_hit = hit,
        };
        s.title_worktrees.draw(c, s.locale);
        if (s.active_tab != .workspace) s.document_nav.open = false;
        s.document_nav.draw(c, s.locale, &s.workspace);
        s.debugger.schedule(c);
        s.debugger.drawDialogs(c, s.locale);
        s.embedded_tasks.draw(c, s.locale);
        s.drawPathDialog(c);
        s.git_diff.draw(c, s.locale, &s.workspace.editor_settings, if (s.git_panel) |*result| result else null, &s.git_actions, s.security.mode == .trusted or s.security.mode == .blanket);
        s.git_actions.drawReview(c, s.locale, &s.workspace.editor_settings, if (s.git_panel) |*result| result else null);
        if (s.security.mode != .trusted and s.security.mode != .blanket) {
            s.git_history.open = false;
            s.git_history_list.open = null;
        }
        @import("git_commit_diff.zig").draw(&s.git_history_list, c, s.locale, &s.workspace.editor_settings, s.git_avatars);
        s.git_remote.drawDialogs(c, s.locale, s.security.mode == .trusted or s.security.mode == .blanket);
        s.git_history.draw(c, s.locale, &s.workspace.editor_settings, if (s.git_history_data) |*result| result else null, s.workspace.currentBlame(), s.git_avatars);
        if (!s.preferences.detached or s.security.prompt.kind != .blanket)
            s.security.prompt.draw(c, s.locale);
        s.settings_file.drawConfirm(s, c);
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
        const creating = s.path_dialog_kind == .create_file;
        const title = if (creating) (if (s.locale == .en) "New File" else "新建文件") else s.locale.text(if (saving) .save_as else if (folder) .open_folder else .open_file);
        dialog.setName(title);
        ui.text(c, title, .{ .weight = .semibold });
        const label = switch (s.locale) {
            .en => if (creating) "Project-relative file path" else if (saving) "New file path" else if (folder) "Existing folder path" else "Existing file path",
            .zh_cn => if (creating) "项目内的相对文件路径" else if (saving) "新文件路径" else if (folder) "现有文件夹路径" else "现有文件路径",
        };
        if (s.path_dialog_value == null) {
            s.path_dialog_value = ui.EditBuffer.init(c.gpa);
            s.path_dialog_value.?.max_bytes = std.Io.Dir.max_path_bytes;
            s.path_dialog_value.?.reject_nul = true;
        }
        const field = ui.textField(c, label, &s.path_dialog_value.?, .{ .key = "location-path", .placeholder = label });
        if (c.focus == 0) c.setFocus(c.preferredFocusWithin(dialog.panel.id()) orelse 0);
        if (field.changed) s.path_dialog_failed = false;
        if (s.path_dialog_failed) ui.text(c, if (creating)
            (if (s.locale == .en) "Could not create the file. Check access, its parent folder, and whether it already exists." else "无法新建文件。请检查访问权限、父文件夹，以及该文件是否已存在。")
        else
            s.locale.text(if (saving) .save_as_failed else .open_location_failed), .{ .wrap = true });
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
        if (panel_dock.selected(s, sidebar)) return panel_dock.close(s);
        s.center.zoomed = false;
        panel_dock.show(s, sidebar);
    }

    pub fn revealConversation(s: *Shell, c: *ui.Context) void {
        if (!s.agent_chat_enabled) return;
        const chat = s.conversation orelse return;
        if (chat.sessionAt(chat.active).deleted) return;
        chat.select(chat.active);
        s.active_tab = .chat;
        s.focus_request = .center;
        c.changed = true;
    }
};

test {
    _ = @import("log_viewer_test.zig");
    _ = @import("sidebar_test.zig");
    _ = @import("app_menu_test.zig");
    _ = @import("center_test.zig");
    _ = @import("extensions_page_test.zig");
    _ = @import("file_icons_test.zig");
    _ = @import("navigation_test.zig");
    _ = @import("root_test.zig");
    _ = @import("document_tabs.zig");
    _ = @import("window_title.zig");
    _ = @import("editor_assistance.zig");
    _ = @import("editor_completion.zig");
    _ = @import("editor_annotations.zig");
    _ = @import("editor_document_lsp.zig");
    _ = @import("definition_results.zig");
    _ = @import("language_service.zig");
    _ = Debugger;
    _ = EmbeddedTasks;
    _ = @import("outline_panel.zig");
    _ = @import("git_panel.zig");
    _ = @import("git_actions.zig");
    _ = @import("git_diff.zig");
    _ = @import("git_history.zig");
    _ = @import("editor_git_gutter.zig");
    _ = WorkspaceSecurity;
}
