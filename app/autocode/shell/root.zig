//! Workbench API and window-owned tab, panel and focus state.
const std = @import("std");
const ui = @import("zigui_ui");
const i18n = @import("autocode_i18n");
const Locale = i18n.Locale;
const Message = i18n.Message;
const app_menu = @import("menus/app_menu.zig");
const central = @import("layout/center.zig");
const dock = @import("layout/dock.zig");
const theme_picker = @import("settings/pages/workspace/theme_picker.zig");
const settings_menu = @import("menus/settings_menu.zig");
const settings_page = @import("settings/settings_page.zig");
const settings = @import("autocode_settings_contract");
const nav = @import("navigation/navigation.zig");
const document_nav = @import("editor/document_nav.zig");
pub const WorkspaceSecurity = @import("workspace/workspace_security.zig");
pub const SettingsPage = settings_page.Page;
pub const SettingsZoom = settings_page.Zoom;
pub const SettingsDocument = @import("settings/documents/preferences.zig").State;
pub const ModelServices = settings_page.ModelServices;
pub const CodingPartnerProvider = @import("settings/pages/coding_partners.zig").Provider;
pub const extensions_page = @import("extensions/extensions_page.zig");
/// Host-projected Markdown resources and local navigation intents.
pub const Markdown = @import("editor/markdown/actions.zig");
pub const Workspace = @import("workspace/workspace.zig").Workspace;
pub const FileIconsProvider = @import("workspace/workspace.zig").FileIconsProvider;
pub const Conversation = @import("chat/conversation.zig").Conversation;
pub const TerminalPane = @import("terminal/terminal_pane.zig").TerminalPane;
pub const TerminalTabs = @import("terminal/terminal_tabs.zig").State;
pub const Debugger = @import("debugger/debugger_view.zig").State;
pub const EmbeddedTasks = @import("tasks/embedded_tasks.zig");
pub const GitRemote = @import("git/git_remote.zig").State;
pub const GitAvatarSource = @import("git/git_history.zig").AvatarSource;
/// A zero-based source position for a requested file preview.
pub const PreviewPosition = document_nav.Position;
pub const finderIncludesIgnored = nav.finderIncludesIgnored;
pub const navigation_search_options = document_nav.matchOptions;

pub const Tab = central.Tab;
pub const PreviewSource = central.PreviewSource;
pub const Command = app_menu.Command;
pub const Shortcut = settings.Shortcut;

const frame = @import("layout/workbench_frame.zig");
const path_dialog = @import("workspace/path_dialog.zig");
const panel_dock = @import("layout/panel_dock.zig");
const Panel = dock.Panel;
const Sidebar = dock.Sidebar;
const LeftDock = dock.LeftDock;
const FocusDestination = enum { sidebar, center };
const TerminalSettings = settings.Terminal;

/// Per-window UI state. The host retains the conversation, terminal and borrowed snapshots.
pub const Shell = struct {
    const General = settings.General;
    pub const OpenKind = path_dialog.OpenKind;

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
    title_worktrees: @import("layout/title_worktrees.zig").Picker = .{},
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
    keymap: @import("settings/documents/keymap.zig").Editor = .{},
    keymap_return: Tab = .overview,
    settings_file: SettingsDocument = .{},
    preferences: settings_page.Page = .{},
    extensions: extensions_page.Page = .{},
    extensions_open: bool = false,
    navigation: nav.Picker = .{},
    panel_search: nav.Picker = .{ .mode = .project },
    outline: @import("navigation/outline_controls.zig").State = .{},
    git_panel: ?@import("autocode_project_contract").GitPanelResult = null,
    git_diff: @import("git/git_diff.zig").State = .{},
    git_actions: @import("git/git_actions.zig").State = .{},
    git_dock: @import("git/git_dock.zig").State = .{},
    git_remote: @import("git/git_remote.zig").State = .{},
    git_history: @import("git/git_history.zig").State = .{},
    git_avatars: ?GitAvatarSource = null,
    git_history_data: ?@import("autocode_project_contract").GitHistory = null,
    git_history_list: @import("git/git_history_list.zig").State = .{},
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

    /// Attach the chat sidebar and show the welcome page when no chat is open.
    pub fn showConversationWorkspace(s: *Shell, chat: *Conversation, terminal: *TerminalPane) void {
        s.conversation = chat;
        s.terminal = terminal;
        s.left.panel.open = true;
        s.left.active = .conversations;
        s.active_tab = if (s.hasChatTab()) .chat else .overview;
        s.workspace_open = false;
    }

    pub fn windowTitle(s: *const Shell, buf: []u8) []const u8 {
        return @import("layout/window_title.zig").render(s, buf);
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
        if (s.active_tab == .workspace) {
            s.active_tab = if (s.hasChatTab())
                .chat
            else if (s.extensions_open)
                .extensions
            else if (s.keymap.open)
                .keymap
            else
                .overview;
        }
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
            if (s.active_tab == .chat) {
                s.active_tab = if (s.workspace_open)
                    .workspace
                else if (s.extensions_open)
                    .extensions
                else if (s.keymap.open)
                    .keymap
                else
                    .overview;
            }
        }
        s.focus_request = .center;
        c.changed = true;
    }

    /// Deletes history and closes the corresponding tab as one state transition.
    pub fn deleteConversation(s: *Shell, c: *ui.Context, index: usize) void {
        const chat = s.conversation orelse return;
        const active = chat.active == index;
        chat.delete(index);
        if (active and !s.hasChatTab()) {
            s.center.split = null;
            s.center.zoomed = false;
            if (s.active_tab == .chat) {
                s.active_tab = if (s.workspace_open)
                    .workspace
                else if (s.extensions_open)
                    .extensions
                else if (s.keymap.open)
                    .keymap
                else
                    .overview;
            }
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
            s.closeEmptyWindow();
    }

    fn closeEmptyWindow(s: *const Shell) bool {
        if (s.workspace_open or s.extensions_open or s.keymap.open or
            s.settings_file.buffer != null or s.hasChatTab()) return false;
        return switch (s.general.when_closing_with_no_tabs) {
            .keep_window_open => false,
            .platform_default => @import("builtin").os.tag == .windows,
            .close_window => true,
        };
    }

    pub fn hideExtensions(s: *Shell) void {
        s.extensions_open = false;
        if (s.active_tab == .extensions) {
            s.active_tab = if (s.hasChatTab())
                .chat
            else if (s.workspace_open)
                .workspace
            else if (s.keymap.open)
                .keymap
            else
                .overview;
        }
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
        if (s.closeEmptyWindow()) c.request(.close);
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
        path_dialog.clear(&s.path_dialog_value);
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
        return frame.settingsOpen(s);
    }

    /// Draws the workspace. Dock preferences are retained across resize and hide/show.
    pub fn view(s: *Shell, c: *ui.Context) void {
        frame.draw(s, c);
    }

    /// Reset the owned input before asking the user for another path.
    pub fn showPathDialog(s: *Shell, kind: OpenKind) void {
        path_dialog.clear(&s.path_dialog_value);
        s.path_dialog_kind = kind;
        s.path_dialog_open = true;
        s.path_dialog_submit = false;
        s.path_dialog_failed = false;
    }

    /// Runs a menu command as either menu would; used by the release smoke test.
    pub fn dispatchCommand(s: *Shell, c: *ui.Context, cmd: Command) void {
        @import("menus/workbench_commands.zig").dispatch(s, c, cmd);
    }

    /// Replaces borrowed preferences; only a changed default clears its resize overrides.
    pub fn setTerminalPreferences(s: *Shell, prefs: TerminalSettings) void {
        const pane = s.terminal orelse return;
        if (prefs.default_width != pane.prefs.default_width) {
            s.terminal_extents.set(.left, null);
            s.terminal_extents.set(.right, null);
        }
        if (prefs.default_height != pane.prefs.default_height)
            s.terminal_extents.set(.bottom, null);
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
    _ = @import("logging/log_viewer_test.zig");
    _ = @import("layout/sidebar_test.zig");
    _ = @import("menus/app_menu_test.zig");
    _ = @import("layout/center_test.zig");
    _ = @import("extensions/extensions_page_test.zig");
    _ = @import("workspace/file_icons_test.zig");
    _ = @import("navigation/navigation_test.zig");
    _ = @import("root_test.zig");
    _ = @import("editor/document_tabs.zig");
    _ = @import("layout/window_title.zig");
    _ = @import("editor/editor_assistance.zig");
    _ = @import("editor/editor_completion.zig");
    _ = @import("editor/editor_annotations.zig");
    _ = @import("editor/editor_document_lsp.zig");
    _ = @import("editor/definition_results.zig");
    _ = @import("editor/language_service.zig");
    _ = Debugger;
    _ = EmbeddedTasks;
    _ = @import("navigation/outline_panel.zig");
    _ = @import("git/git_panel.zig");
    _ = @import("git/git_actions.zig");
    _ = @import("git/git_diff.zig");
    _ = @import("git/git_history.zig");
    _ = @import("editor/editor_git_gutter.zig");
    _ = WorkspaceSecurity;
}
