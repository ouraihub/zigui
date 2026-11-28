//! Dock layout, tabs, and workspace presentation.
const std = @import("std");
const ui = @import("zigui_ui");
const i18n = @import("autocode_i18n");
const Locale = i18n.Locale;
const Message = i18n.Message;
const app_menu = @import("app_menu.zig");
const central = @import("center.zig");
const theme_picker = @import("theme_picker.zig");
const settings_menu = @import("settings_menu.zig");
const settings_page = @import("settings_page.zig");
const nav = @import("navigation.zig");
const document_nav = @import("document_nav.zig");
pub const extensions_page = @import("extensions_page.zig");
pub const Workspace = @import("workspace.zig").Workspace;
pub const FileIconsProvider = @import("workspace.zig").FileIconsProvider;
pub const Conversation = @import("conversation.zig").Conversation;
pub const TerminalPane = @import("terminal_pane.zig").TerminalPane;
/// A zero-based source position for a requested file preview.
pub const PreviewPosition = document_nav.Position;

pub const Tab = central.Tab;

const Dock = enum {
    left,
    right,
    bottom,

    fn separator(self: Dock) Message {
        return switch (self) {
            .left => .resize_left,
            .right => .resize_right,
            .bottom => .resize_bottom,
        };
    }
};

const Panel = struct { open: bool = true, extent: f32 };
const Sidebar = enum {
    project,
    conversations,

    fn label(sidebar: Sidebar) Message {
        return switch (sidebar) {
            .project => .explorer,
            .conversations => .chat,
        };
    }

    fn icon(sidebar: Sidebar) ui.Icon {
        return switch (sidebar) {
            .project => .file,
            .conversations => .chat,
        };
    }
};
const LeftDock = struct {
    panel: Panel = .{ .extent = 236 },
    active: Sidebar = .project,
};
const FocusDestination = enum { sidebar, center };
const rail_width: f32 = 42;
const center_min: f32 = 240;
const side_min: f32 = 112;
const bottom_min: f32 = 108;
const center_height_min: f32 = 215;
const caption_height: f32 = 29;
const status_height: f32 = 26;
const default_terminal_extent: f32 = 320;

pub const Shell = struct {
    pub const OpenKind = enum { file, folder, close_project };

    left: LeftDock = .{},
    right: Panel = .{ .open = false, .extent = 248 },
    bottom: Panel = .{ .open = false, .extent = 224 },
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
        s.bottom = .{ .extent = default_terminal_extent };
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

    fn panel(s: *Shell, dock: Dock) *Panel {
        return switch (dock) {
            .left => &s.left.panel,
            .right => &s.right,
            .bottom => &s.bottom,
        };
    }

    /// True while the management menu or a settings dialog owns focus.
    pub fn settingsOpen(s: *const Shell) bool {
        return s.theme_picker.open or s.icon_picker.open or s.settings_menu.keymap_open or
            s.settings_menu.open or s.preferences.open or s.navigation.open or s.document_nav.open;
    }

    /// Draws the workspace. Dock preferences are retained across resize and hide/show.
    pub fn view(s: *Shell, c: *ui.Context) void {
        const th = c.theme;
        const m = th.controls;
        const grip = m.inset;
        const title = if (s.project_name) |name|
            c.alloc().print("Autocode  /  {s}", .{name}) catch
                @panic("workbench caption: out of memory")
        else
            "Autocode";
        const menu_was_open = s.menu.open;
        const settings_were_open = s.settingsOpen();
        if (s.menu.draw(
            c,
            s.locale,
            title,
            caption_height,
            !s.center.zoomed and s.left.panel.open,
            !s.center.zoomed and s.bottom.open,
            nav.enabled(s),
            s.center.split_menu or s.settingsOpen(),
        )) |cmd| {
            s.dispatchMenu(c, cmd);
        }
        if (s.menu.shortcut(&c.input, menu_was_open or s.menu.open or
            s.center.split_menu or s.settingsOpen())) |cmd| s.dispatchMenu(c, cmd);
        ui.divider(c);
        const manage_anchor = blk: {
            const body = ui.div(c).row().wFull().h(0).grow(1).clip().bg(th.background);
            defer body.end();
            const anchor = s.activityBar(c);
            const budget = @max(0, c.size.w - rail_width - center_min);
            const left = !s.center.zoomed and s.left.panel.open and budget >= side_min + grip;
            const right = !s.center.zoomed and s.right.open and budget >= (if (left) 2 else @as(f32, 1)) *
                (side_min + grip);
            const capacity = budget - (if (left) grip else 0) - (if (right) grip else 0);
            const left_w = if (left) @min(s.left.panel.extent, capacity -
                (if (right) side_min else @as(f32, 0))) else 0;
            const right_w = if (right) @min(s.right.extent, capacity - left_w) else 0;
            const sidebar = if (left) s.dockPane(c, .left, left_w) else null;
            if (left) s.resize(c, .left, side_min, capacity - right_w, grip);
            {
                const center = ui.div(c).w(0).grow(1).hFull().clip();
                defer center.end();
                const max = c.size.h - caption_height - status_height - center_height_min - grip;
                const bottom = !s.center.zoomed and s.bottom.open and max >= bottom_min;
                const extent = if (bottom) @min(s.bottom.extent, max) else 0;
                const focus = central.draw(s, c, .{
                    .w = @max(0, c.size.w - rail_width - left_w - right_w -
                        (if (left) grip else 0) - (if (right) grip else 0)),
                    .h = @max(0, c.size.h - caption_height - status_height - 2 -
                        (if (bottom) extent + grip else 0)),
                });
                s.updateFocus(c, sidebar, focus);
                if (bottom) {
                    s.resize(c, .bottom, bottom_min, max, grip);
                    _ = s.dockPane(c, .bottom, extent);
                }
            }
            if (right) {
                s.resize(c, .right, side_min, capacity - left_w, grip);
                _ = s.dockPane(c, .right, right_w);
            }
            break :blk anchor;
        };
        ui.divider(c);
        const status = ui.div(c).row().wFull().h(status_height).shrink(0).px(m.gap)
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
                .size = status_height - 2,
                .selected = !s.center.zoomed and s.bottom.open,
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
            .open_settings => s.preferences.open = true,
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

    fn toggleTerminal(s: *Shell, c: *ui.Context) void {
        if (s.center.zoomed) {
            s.center.zoomed = false;
            s.bottom.open = true;
        } else s.bottom.open = !s.bottom.open;
        c.changed = true;
    }

    fn activityBar(s: *Shell, c: *ui.Context) ui.Id {
        const th = c.theme;
        const rail = ui.div(c).w(rail_width).hFull().shrink(0).py(th.controls.inset)
            .gap(2 * th.controls.inset).itemsCenter().clip().bg(th.title_background orelse th.surface);
        defer rail.end();
        s.sidebarButton(c, .project);
        if (s.conversation != null) {
            s.sidebarButton(c, .conversations);
        } else {
            if (ui.iconButton(c, "right", s.locale.text(.chat), .chat, .{
                .selected = s.right.open,
            }).clicked) s.right.open = !s.right.open;
            if (ui.iconButton(c, "bottom", s.locale.text(.output), .terminal, .{
                .selected = s.bottom.open,
            }).clicked) s.toggleTerminal(c);
        }
        ui.spacer(c);
        const manage = ui.iconButton(c, "manage", s.locale.text(.manage), .gear, .{
            .size = rail_width - 8,
            .disabled = s.menu.open or s.center.split_menu or s.settingsOpen(),
            .svg = if (s.activity_icons) |cache| .{
                .cache = cache,
                .source = @embedFile("activity_icons/activity_settings.svg"),
            } else null,
        });
        if (manage.clicked) s.settings_menu.open = true;
        return manage.id;
    }

    fn sidebarButton(s: *Shell, c: *ui.Context, sidebar: Sidebar) void {
        const selected = !s.center.zoomed and s.left.panel.open and s.left.active == sidebar;
        if (ui.iconButton(c, @tagName(sidebar), s.locale.text(sidebar.label()), sidebar.icon(), .{
            .size = rail_width - 8,
            .selected = selected,
            .svg = if (s.activity_icons) |cache| .{ .cache = cache, .source = switch (sidebar) {
                .project => @embedFile("activity_icons/activity_explorer.svg"),
                .conversations => @embedFile("activity_icons/tabler_cat.svg"),
            } } else null,
        }).clicked) s.toggleSidebar(sidebar);
    }

    fn toggleSidebar(s: *Shell, sidebar: Sidebar) void {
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

    fn updateFocus(s: *Shell, c: *ui.Context, sidebar: ?ui.Id, center: ?ui.Id) void {
        if (s.focus_request) |destination| {
            s.focus_request = null;
            const target = if (destination == .sidebar)
                (if (sidebar) |id| c.preferredFocusWithin(id) else null) orelse center
            else
                center;
            c.setFocus(target orelse 0);
        }

        // Focus shortcuts leave the sidebar open; clicking its active icon closes it.
        if (s.menu.open or s.center.split_menu or s.settingsOpen() or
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

    fn resize(s: *Shell, c: *ui.Context, dock: Dock, min: f32, max: f32, grip: f32) void {
        ui.splitter(c, @tagName(dock.separator()), s.locale.text(dock.separator()), &s.panel(dock).extent, .{
            .axis = if (dock == .bottom) .y else .x,
            .sign = if (dock == .left) 1 else -1,
            .min = min,
            .max = max,
            .grip = grip,
        });
    }

    fn dockPane(s: *Shell, c: *ui.Context, dock: Dock, extent: f32) ?ui.Id {
        if (dock == .left and s.left.active == .conversations) if (s.conversation) |chat| {
            c.key("conversations-panel");
            const pane = ui.div(c).w(extent).hFull().p(c.theme.controls.gap).shrink(0)
                .clip().bg(c.theme.panel_background orelse c.theme.surface);
            defer pane.end();
            if (chat.sidebar(c, s.locale)) {
                s.active_tab = .chat;
                s.focus_request = .center;
                c.changed = true;
            }
            return pane.id();
        };
        if (dock == .bottom) if (s.terminal) |terminal| {
            if (terminal.view(c, s.locale, extent)) {
                s.bottom.open = false;
                c.changed = true;
            }
            return null;
        };
        c.keyInt(@backingInt(dock));
        const m = c.theme.controls;
        const b = ui.div(c).p(m.gap).gap(m.inset).clip().shrink(0)
            .bg(if (dock == .bottom) c.theme.content_background orelse c.theme.background else c.theme.panel_background orelse c.theme.surface);
        defer b.end();
        _ = if (dock == .bottom) b.wFull().h(extent) else b.w(extent).hFull();
        c.node(b.index).semantic = .group;
        const heading: Message = switch (dock) {
            .left => .files,
            .right => .session,
            .bottom => .workspace_output,
        };
        c.node(b.index).name = s.locale.text(heading);
        if (dock == .left) {
            // Empty/loading trees still need a visible, named focus target.
            c.node(b.index).focusable = true;
            if (c.focus == b.id()) _ = b.border(c.theme.focus, m.focus_width);
        }
        const label = ui.div(c).wFull().h(c.theme.font_size * 1.5).shrink(0);
        ui.text(c, s.locale.text(heading), .{ .weight = .semibold, .truncate = true });
        const text = c.node(label.index).first_child;
        c.node(text).name = null;
        label.end();
        if (dock != .left) {
            ui.text(c, s.locale.text(if (dock == .right) .chat_unavailable else .terminal_unavailable), .{
                .color = c.theme.muted,
                .wrap = true,
            });
            return null;
        }
        if (s.workspace.watch_failed)
            ui.text(c, s.locale.text(.watch_failed), .{ .color = c.theme.muted, .truncate = true });
        const headings: f32 = if (s.workspace.watch_failed) 2 else 1;
        s.workspace.tree(c, s.locale, availableHeight(c, b, 2 * m.gap, headings));
        return b.id();
    }
};

test {
    _ = @import("sidebar_test.zig");
    _ = @import("app_menu_test.zig");
    _ = @import("center_test.zig");
    _ = @import("extensions_page_test.zig");
    _ = @import("file_icons_test.zig");
    _ = @import("navigation_test.zig");
}

fn availableHeight(c: *ui.Context, box: ui.Div, padding: f32, headings: f32) f32 {
    const rect = c.rectOf(box.id()) orelse {
        c.changed = true;
        return 0;
    };
    return @max(0, rect.h - padding - headings * (1.5 * c.theme.font_size + c.theme.controls.gap));
}
