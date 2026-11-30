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
const nav = @import("navigation.zig");
const document_nav = @import("document_nav.zig");
pub const SettingsPage = settings_page.Page;
pub const ModelServices = settings_page.ModelServices;
pub const CodingPartnerProvider = @import("coding_partners.zig").Provider;
pub const extensions_page = @import("extensions_page.zig");
pub const Workspace = @import("workspace.zig").Workspace;
pub const FileIconsProvider = @import("workspace.zig").FileIconsProvider;
pub const Conversation = @import("conversation.zig").Conversation;
pub const TerminalPane = @import("terminal_pane.zig").TerminalPane;
/// A zero-based source position for a requested file preview.
pub const PreviewPosition = document_nav.Position;

pub const Tab = central.Tab;

const Panel = dock.Panel;
const Sidebar = dock.Sidebar;
const LeftDock = dock.LeftDock;
const FocusDestination = enum { sidebar, center };
const TerminalSettings = @import("autocode_settings_contract").Terminal;

pub const Shell = struct {
    pub const OpenKind = enum { file, folder, close_project };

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
    locale: Locale = .zh_cn,
    workspace: Workspace = .{},
    /// Borrowed for the window lifetime; independent of the active file icon theme.
    activity_icons: ?*ui.SvgCache = null,
    conversation: ?*Conversation = null,
    terminal: ?*TerminalPane = null,
    focus_request: ?FocusDestination = null,
    project_name: ?[]const u8 = null,
    menu: app_menu.Menu = .{},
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
        s.workspace_open = false;
        s.center.split = null;
        if (s.active_tab == .workspace) s.active_tab = if (s.conversation != null) .chat else .overview;
        s.focus_request = .center;
    }

    /// Releases central navigation history, owned by the caller's UI allocator.
    pub fn deinit(s: *Shell, gpa: std.mem.Allocator) void {
        s.center.deinit(gpa);
        s.workspace.deinit(gpa);
        s.theme_picker.deinit();
        s.icon_picker.deinit();
        s.extensions.deinit();
        s.preferences.deinit();
        s.navigation.deinit();
        s.document_nav.deinit();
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
            s.settings_menu.open or (s.preferences.open and !s.preferences.detached) or s.navigation.open or s.document_nav.open;
    }

    /// Draws the workspace. Dock preferences are retained across resize and hide/show.
    pub fn view(s: *Shell, c: *ui.Context) void {
        const th = c.theme;
        const m = th.controls;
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
        if (s.menu.shortcut(&c.input, menu_was_open or s.menu.open or
            s.center.split_menu or s.settingsOpen() or chat_menu_open or
            c.keyboard_target != 0)) |cmd| s.dispatchMenu(c, cmd);
        ui.divider(c);
        const manage_anchor = dock.drawBody(s, c);
        ui.divider(c);
        const status = ui.div(c).row().wFull().h(dock.status_height).shrink(0).px(m.gap)
            .itemsCenter().bg(th.title_background orelse th.surface).clip();
        defer status.end();
        const default_status: Message = if (s.conversation == null)
            .status_read_only
        else
            .status_workspace;
        const status_label = s.path_notice orelse if (s.open_failed)
            Message.open_location_failed
        else
            default_status;
        ui.text(c, s.locale.text(status_label), .{ .size = th.font_size * 0.78, .color = th.muted });
        if (s.terminal != null) {
            ui.spacer(c);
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
        if ((menu_was_open or settings_were_open) and !s.menu.open and !s.settingsOpen() and
            !c.hasNode(c.focus))
        {
            s.focus_request = .center;
            c.changed = true;
        }
    }

    /// Runs a menu command as either menu would; used by the release smoke test.
    pub fn dispatchCommand(s: *Shell, c: *ui.Context, cmd: app_menu.Command) void {
        s.dispatchMenu(c, cmd);
    }

    fn dispatchMenu(s: *Shell, c: *ui.Context, cmd: app_menu.Command) void {
        if (!nav.enabled(s).contains(cmd)) return;
        switch (cmd) {
            .quit, .close_window => c.request(.close),
            .open_file => s.open_location = .file,
            .open_folder => s.open_location = .folder,
            .close_project => s.open_location = .close_project,
            .close_editor => s.hideWorkspace(),
            .sidebar => s.toggleSidebar(s.left.active),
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
            .project_panel => {
                s.center.zoomed = false;
                s.showSidebar(.project);
            },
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
        if (s.focus_request) |destination| {
            s.focus_request = null;
            const target = if (destination == .sidebar)
                (if (sidebar) |id| c.preferredFocusWithin(id) else null) orelse center
            else
                center;
            c.setFocus(target orelse 0);
        }

        // Focus shortcuts leave the sidebar open; clicking its active icon closes it.
        if (s.menu.open or s.center.split_menu or s.settingsOpen() or c.keyboard_target != 0 or
            c.input.preedit != null or
            !c.input.keyPressed(.e, .{ .ctrl = true, .shift = true })) return;
        const in_sidebar = if (sidebar) |id| c.focusWithin(id) else false;
        if (s.left.active == .project and in_sidebar) {
            s.focus_request = .center;
        } else {
            s.center.zoomed = false;
            s.showSidebar(.project);
        }
        c.changed = true;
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
}
