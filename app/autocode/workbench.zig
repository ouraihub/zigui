//! UI-thread workspace ownership and translation of background results into shell snapshots.
const std = @import("std");
const ui = @import("zigui_ui");
const base = @import("zigui_base");
const project = @import("autocode_project");
const Shell = @import("autocode_shell").Shell;
const settings = @import("autocode_settings");
const settings_window = @import("host/settings/settings_window.zig");
const settings_changes = @import("host/settings/settings_changes.zig");
const settings_projection = @import("host/settings/settings_projection.zig");
const coding_partners = @import("host/agents/coding_partners_host.zig");
const agent_chat_host = @import("host/agents/agent_chat_host.zig");
const markdown = @import("zigui_markdown");
const terminal_host = @import("host/terminal/terminal_host.zig");
const ExtensionHost = @import("host/extensions/extension_host.zig").Host;
const file_icons = @import("host/extensions/icon_provider.zig");
const lsp = @import("lsp/controller.zig");
const locations = @import("host/workspace/workspace_locations.zig");
const search_host = @import("host/workspace/project_search_host.zig");
const agents = @import("agents/controller.zig");
const ProviderHost = @import("host/model_services/model_services_adapter.zig").Host;
const partner_settings = @import("agents/partner_settings.zig");
const engines = @import("agents/engine_manager.zig");
const trust = @import("host/workspace/workspace_trust.zig");
const editor = @import("host/editor/workspace_editor.zig");
const file_view = @import("host/editor/file_view_state.zig");
const file_scan = @import("host/workspace/workspace_scan_host.zig");
const definitions = @import("host/editor/workspace_definition.zig");
const previews = @import("host/editor/workspace_preview.zig");
const language_host = @import("host/editor/workspace_language.zig");
const extension_actions = @import("host/extensions/extension_actions.zig");
const update_check = @import("autocode_update");
const StartupTiming = @import("startup/startup_timing.zig").Timing;

pub const Workbench = struct {
    allocator: std.mem.Allocator,
    /// Borrowed stable slot; its snapshot is replaced only between frames.
    config: *settings.Config,
    retired_config: ?settings.Config = null,
    window: *ui.platform.Window,
    settings_window: ?*ui.platform.Window = null,
    settings_disk: @import("host/settings/settings_document_host.zig").Disk = .{},
    native_settings: bool = false,
    log: base.Logger,
    log_level_runtime: ?*std.atomic.Value(u8) = null,
    log_level_pinned: bool = false,
    log_refresh_at: ?i96 = null,
    io: std.Io,
    config_dir: ?std.Io.Dir = null,
    workspace_path: ?[]u8 = null,
    workspace_trust: trust.State = .{},
    editor: editor.State = .{},
    debugger: @import("platform/windows/debugger.zig").Host = .{},
    embedded_tasks: @import("host/tasks/embedded_tasks_host.zig").Host = .{},
    git_remote: @import("host/git/git_remote_host.zig").State = .{},
    window_routing: ?*@import("platform/windows/window_routing.zig").Listener = null,
    close_approved: bool = false,
    agent_sleep_inhibited: bool = false,
    updates: ?update_check.Checker = null,
    update_text: [224]u8 = undefined,
    locale_override: ?@import("autocode_i18n").Locale = null,
    applied_theme_name: ?[]const u8 = null,
    /// Session-only editor font size from View → Zoom; null follows settings.json.
    buffer_zoom: ?f32 = null,
    terminals: terminal_host.Sessions = .{},
    terminal_env: ?*const std.process.Environ.Map = null,
    terminal_fixture: bool = false,
    terminal_font_source: ?struct {
        text: *ui.platform.DirectWriteText,
        arena: std.mem.Allocator,
    } = null,
    shell: Shell = .{},
    /// Null only in tests that build a workbench without a page host.
    extensions: ?*ExtensionHost = null,
    /// Switches the tree's icon theme; null when the host provides no icon themes.
    icons: ?*file_icons.Provider = null,
    recent: ?struct { history: *@import("host/workspace/recent_projects.zig").History, dir: std.Io.Dir } = null,
    worker: ?*project.Worker = null,
    startup_timing: ?*StartupTiming = null,
    startup_preview_generation: ?u64 = null,
    startup_title_pending: bool = false,
    generation: base.Generation = .{},
    search_generation: base.Generation = .{},
    snapshot: ?project.Snapshot = null,
    finder_snapshot: ?project.Snapshot = null,
    finder_requested: bool = false,
    file_views: file_view.History = .{},
    selected: ?[]u8 = null,
    bytes: ?[]u8 = null,
    lines: ?[][]const u8 = null,
    git_marks: ?[]@import("autocode_project").git.Mark = null,
    git_branch: @import("autocode_project").git.Branch = .{},
    title_worktree_data: ?project.git_worktrees.Snapshot = null,
    linked_title: ?project.git_worktrees.LinkedHead = null,
    git_panel_generation: base.Generation = .{},
    git_panel_requested: bool = false,
    git_history_request: @import("host/git/git_history_host.zig").State = .{},
    image: ?ui.Pixmap = null,
    markdown_doc: ?markdown.Document = null,
    markdown_host: @import("host/editor/markdown_host.zig").State = .{},
    highlights: ?[]settings.HighlightSpan = null,
    draft_syntax: @import("host/editor/draft_syntax.zig").State = .{},
    language: lsp.Controller = .{},
    agent: agents.Controller = .{},
    model_services: ?*ProviderHost = null,
    engine_manager: ?*engines.Manager = null,
    partners: partner_settings.Settings = .{},
    agent_home: ?[]const u8 = null,
    document_generation: base.Generation = .{},
    language_edit: ?struct { generation: usize, revision: u64 } = null,
    definition_target: ?definitions.Pending = null,
    preview_position: ?@import("autocode_shell").PreviewPosition = null,

    /// Opens the initial project through the same location handler as the File menu.
    pub fn open(self: *Workbench, path: []const u8) void {
        locations.apply(self, .folder, path);
    }

    /// Joins the worker before the window or its wake target can be released.
    pub fn deinit(self: *Workbench) void {
        if (self.engine_manager) |manager| manager.join();
        settings_window.close(self);
        self.agent.deinit();
        agent_chat_host.syncAwake(self);
        self.agent.closeCatalog();
        self.debugger.stop(self);
        self.git_remote.deinit(self);
        locations.close(self);
        self.embedded_tasks.deinit(self);
        self.git_history_request.avatars.deinit(self.allocator);
        self.markdown_host.images.deinit(self.allocator);
        trust.deinit(self);
        editor.release(self);
        self.editor.deinit(self.allocator);
        if (self.updates) |*checker| checker.deinit();
        self.shell.deinit(self.allocator);
        if (self.retired_config) |*old| old.deinit();
    }

    pub fn beforeDestroy(ptr: *anyopaque) void {
        const self: *Workbench = @ptrCast(@alignCast(ptr));
        if (self.window_routing) |listener| listener.deinit();
        if (self.updates) |*checker| checker.cancel();
        trust.closing(self);
        self.git_history_request.avatars.stop();
        self.markdown_host.images.stop();
        self.agent.deinit();
        agent_chat_host.syncAwake(self);
        self.agent.closeCatalog();
        if (self.engine_manager) |manager| manager.join();
        if (self.model_services) |host| host.stop();
        settings_window.close(self);
    }

    pub fn allowClose(ptr: *anyopaque) bool {
        const self: *Workbench = @ptrCast(@alignCast(ptr));
        if (self.window.picking_path) return false;
        if (self.shell.settings_file.dirty()) {
            self.shell.settings_file.reveal(&self.shell);
            self.shell.settings_file.notice = .close_window;
            self.window.waker().wake();
            return false;
        }
        if (!editor.canLeave(self)) {
            self.close_approved = false;
            self.window.waker().wake();
            return false;
        }
        if (self.close_approved) {
            self.close_approved = false;
            return true;
        }
        if (self.workspace_path == null and (self.agent.worker == null or !self.config.editor.flag(.agent_chat_confirm_quit_while_working, null))) return true;
        trust.requestWindowClose(self);
        return false;
    }

    pub fn beforeFrame(ptr: *anyopaque) void {
        const self: *Workbench = @ptrCast(@alignCast(ptr));
        trust.refresh(self);
        defer self.markdown_host.beforeFrame(self);
        self.git_history_request.avatars.beforeFrame(self);
        editor.beforeFrame(self);
        self.draft_syntax.update(self);
        self.debugger.beforeFrame(self);
        self.embedded_tasks.beforeFrame(self);
        @import("host/settings/general_updates.zig").refresh(self);
        coding_partners.poll(self);
        agent_chat_host.beforeFrame(self);
        if (self.settings_window == null) if (self.model_services) |host| host.beforeFrame(&self.shell.preferences);
        terminal_host.refresh(self);
        const worker = self.worker orelse return;
        defer language_host.beforeFrame(self);
        var update = worker.take();
        defer update.deinit(self.allocator);
        search_host.receive(self, &update.search, update.search_generation);
        file_scan.receive(self, &update.finder);
        defer self.git_history_request.receive(self, &update.history);
        self.git_history_request.receiveFiles(self, &update.commit_files);
        if (update.git_panel) |result| {
            if (self.git_panel_requested and self.git_panel_generation.isCurrent(update.git_panel_generation)) {
                self.shell.git_diff.restore_review = null;
                if (self.shell.git_panel) |*old| old.deinit();
                self.shell.git_panel = result;
                update.git_panel = null;
            }
        }
        const received_tree = update.tree != null;
        file_scan.receiveTree(self, &update.tree);
        const tracked = if (self.startup_timing) |t| if (t.workspace_generation == self.generation.value) t else null else null;
        if (received_tree and self.shell.workspace.status == .ready) if (tracked) |t| t.workspaceReady(.tree);
        if (update.branch) |branch| {
            self.git_branch = branch;
            self.startup_title_pending = false;
            @import("host/git/title_worktree_host.zig").updateTitle(self);
            if (self.shell.git_branch != null) if (tracked) |t| t.workspaceReady(.git_branch);
        }
        const space = &self.shell.workspace;
        defer if (update.git) |markers| {
            const matches = if (update.git_version) |version|
                self.bytes != null and std.mem.eql(u8, &version, &project.editor_file.digest(self.bytes.?))
            else
                true;
            if (space.selection != null and self.generation.isCurrent(update.git_generation) and matches) {
                if (self.git_marks) |old| self.allocator.free(old);
                self.git_marks = markers catch null;
                if (self.git_marks != null) if (tracked) |t| t.workspaceReady(.git_markers);
                update.git = null;
                space.git_markers = self.git_marks;
                space.git_markers_due = self.window.ctx.time_ms +| @as(u64, @intFromFloat(self.config.editor.number(.git_gutter_debounce, null)));
                self.shell.center.setGitStatus(space.selection, if (self.git_marks) |marks|
                    if (marks.len == 0) null else .modified
                else
                    null);
            }
        };
        if (update.watch_failed) space.watch_failed = true;
        previews.receive(self, &update);
    }

    pub fn afterFrame(ptr: *anyopaque) void {
        const self: *Workbench = @ptrCast(@alignCast(ptr));
        if (self.startup_preview_generation) |generation| {
            if (!self.generation.isCurrent(generation) or !self.shell.workspace_open or
                self.shell.active_tab != .workspace or !self.window.canPresent()) self.releaseStartupScan();
        }
        if (self.startup_timing) |t| {
            const space = &self.shell.workspace;
            if (space.preview == .lines and self.shell.workspace_open and self.shell.active_tab == .workspace) {
                t.documentFrame(self.generation.value, space.edit != null and space.edit_enabled and !space.edit_read_only);
            }
        }
        defer self.shell.git_actions.request = null; // Consume snapshot and editor borrows in this frame.
        defer self.shell.terminal_tabs.action = null;
        defer self.shell.outline.picked = null;
        defer {
            var title: [1024]u8 = undefined;
            self.window.setTitle(self.shell.windowTitle(&title));
        }
        if (self.retired_config) |*old| old.deinit();
        self.retired_config = null;
        settings_window.afterFrame(self);
        @import("host/settings/settings_document_host.zig").afterFrame(self);
        agent_chat_host.dictate(self);
        const prompting = trust.handle(self);
        if (trust.takeBlanket(self)) settings_changes.saveGeneral(self, .{ .trust_all_worktrees = true });
        if (trust.takeWindowClose(self)) {
            self.close_approved = true;
            self.window.requestClose();
            return;
        }
        if (prompting) return;
        self.markdown_host.afterFrame(self);
        @import("host/editor/workspace_code_actions.zig").apply(self);
        editor.afterFrame(self);
        self.debugger.afterFrame(self);
        self.embedded_tasks.afterFrame(self);
        if (locations.handle(self)) return;
        agent_chat_host.afterFrame(self);
        terminal_host.applyIntents(self);
        extension_actions.handle(self);
        search_host.handle(self);
        file_scan.handle(self);
        @import("host/git/git_actions_host.zig").handle(self);
        self.git_remote.handle(self);
        const refresh_git = self.shell.git_dock.refresh_requested;
        self.shell.git_dock.refresh_requested = false;
        if (refresh_git) {
            self.git_history_request.invalidate(self);
            self.git_history_request.avatars.reset(self);
        } else self.git_history_request.avatars.afterFrame(self);
        if (self.shell.panelSelected(.git)) self.shell.git_dock.now = std.Io.Timestamp.now(self.io, .real).toSeconds();
        self.git_history_request.refresh(self);
        self.git_history_request.refreshFiles(self);
        if (self.worker) |worker| {
            const prefs = &self.config.editor;
            const visible = !prefs.flag(.git_disable_git, null) and prefs.flag(.git_enable_status, null) and
                (self.shell.panelSelected(.git) or self.shell.git_diff.open or (self.shell.panelSelected(.outline) and prefs.flag(.outline_panel_git_status, null)));
            if (visible != self.git_panel_requested or (visible and refresh_git)) {
                self.git_panel_requested = visible;
                const generation = self.git_panel_generation.next();
                if (visible) worker.requestGitPanel(generation) else worker.cancelGitPanel();
            }
        }
        const space = &self.shell.workspace;
        if (space.open_request == null) if (self.shell.outline.picked) |point| {
            if (self.shell.outline.pinned) |pin| definitions.openPinned(self, pin.path, pin.hash, point);
            return;
        };
        if (space.open_request == null) language_host.afterFrame(self);
        const requested = space.open_request orelse return;
        space.open_request = null;
        const source = space.open_source;
        space.open_source = .direct;
        const position = self.shell.preview_position;
        self.shell.preview_position = null;
        previews.openPreviewFrom(self, requested, null, source);
        if (space.preview == .loading) {
            self.preview_position = position;
        } else if (position) |point| {
            if (space.preview == .lines) space.jumpToWithCenter(point.line, point.column, point.center);
        }
    }

    /// Queues a workspace-relative preview on the current worker; copies the path.
    pub fn openPreview(self: *Workbench, requested: []const u8, target: ?definitions.Pending) void {
        previews.openPreviewFrom(self, requested, target, .direct);
    }

    pub fn painted(ptr: *anyopaque, visible: bool) void {
        const self: *Workbench = @ptrCast(@alignCast(ptr));
        const space = &self.shell.workspace;
        if (self.shell.workspace_open and self.shell.active_tab == .workspace and space.preview == .lines and visible) {
            if (self.startup_timing) |t| t.documentPresented(self.generation.value);
        }
        if (self.startup_preview_generation) |generation| {
            if (!self.generation.isCurrent(generation) or (visible and space.preview != .loading)) self.releaseStartupScan();
        }
    }

    fn releaseStartupScan(self: *Workbench) void {
        self.startup_preview_generation = null;
        if (self.worker) |worker| worker.releaseStartupScan();
    }

    /// Moves the new snapshot into the live slot and rebinds every borrowed consumer.
    pub fn replaceConfig(self: *Workbench, next: settings.Config) void {
        self.markdown_host.images.reset();
        self.language.reset(&self.shell.workspace.lsp, self.allocator);
        self.shell.outline.unpin();
        const picker = &self.shell.theme_picker;
        const old = self.config;
        self.shell.setKeymap(next.keymap());
        self.shell.preferences.base_keymap = next.base_keymap;
        picker.catalog = next.themeCatalog();
        picker.rebindChoice();
        picker.preview = null;
        picker.highlighted = null;
        picker.package_filter = null;
        const icon_picker = &self.shell.icon_picker;
        icon_picker.catalog = next.icon_catalog;
        icon_picker.rebindChoice();
        icon_picker.open = false;
        icon_picker.preview = null;
        icon_picker.highlighted = null;
        icon_picker.package_filter = null;
        self.shell.preferences.icon_themes = next.icon_catalog;
        // The current frame's accessibility tree can still borrow strings from the old slot.
        if (self.retired_config == null) {
            self.retired_config = old.*;
        } else {
            old.deinit();
        }
        const linked = self.shell.workspace.linked_preview;
        old.* = next;
        if (!next.keil_tasks and self.shell.embedded_tasks.tool == .keil)
            self.embedded_tasks.stop(self);
        if (!next.editor.flag(.restore_on_file_reopen, null)) self.file_views.clear(self.allocator);
        if (next.editor.flag(.git_disable_git, null)) {
            self.shell.git_branch = null;
            self.shell.git_worktree = null;
        }
        if (self.git_marks) |marks| self.allocator.free(marks);
        self.git_marks = null;
        self.shell.workspace.git_markers = null;
        for (self.shell.center.tabs.list.items) |*tab| tab.git = null;
        if (self.worker) |worker| {
            worker.cancelSearch();
            _ = self.search_generation.next();
            self.shell.panel_search.clearSearch();
            worker.cancelGitPanel();
            _ = self.git_panel_generation.next();
            self.git_panel_requested = false;
            if (self.shell.git_panel) |*result| result.deinit();
            self.shell.git_panel = null;
            self.shell.git_diff.open = false;
            self.shell.git_actions.reset();
            self.git_history_request.reset(self);
            file_scan.configure(self, worker);
            if (linked) if (self.selected) |path| editor.refreshPreview(self, path);
        }
        previews.refreshHighlights(self);
        settings_projection.settingsChanged(self);
        editor.beforeFrame(self);
    }
};
