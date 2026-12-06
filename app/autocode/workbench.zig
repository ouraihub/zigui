//! UI-thread workspace ownership and translation of background results into shell snapshots.
const std = @import("std");
const ui = @import("zigui_ui");
const base = @import("zigui_base");
const project = @import("autocode_project");
const Shell = @import("autocode_shell").Shell;
const settings = @import("autocode_settings");
const settings_window = @import("settings_window.zig");
const coding_partners = @import("coding_partners_host.zig");
const agent_chat_host = @import("agent_chat_host.zig");
const markdown = @import("zigui_markdown");
const terminal_host = @import("terminal_host.zig");
const ExtensionHost = @import("extension_host.zig").Host;
const file_icons = @import("icon_provider.zig");
const lsp = @import("lsp/controller.zig");
const locations = @import("workspace_locations.zig");
const search_host = @import("project_search_host.zig");
const agents = @import("agents/controller.zig");
const ProviderHost = @import("model_services_adapter.zig").Host;
const partner_settings = @import("agents/partner_settings.zig");
const managed = @import("agents/managed.zig");
const engines = @import("agents/engine_manager.zig");
const trust = @import("workspace_trust.zig");
const editor = @import("workspace_editor.zig");
const file_view = @import("file_view_state.zig");
const file_scan = @import("workspace_scan_host.zig");
const definitions = @import("workspace_definition.zig");
const definition_position = @import("definition_position.zig");
const update_check = @import("autocode_update");
const StartupTiming = @import("startup_timing.zig").Timing;

pub const Workbench = struct {
    allocator: std.mem.Allocator,
    /// Borrowed stable slot; its snapshot is replaced only between frames.
    config: *settings.Config,
    retired_config: ?settings.Config = null,
    window: *ui.platform.Window,
    settings_window: ?*ui.platform.Window = null,
    settings_disk: @import("settings_document_host.zig").Disk = .{},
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
    embedded_tasks: @import("embedded_tasks_host.zig").Host = .{},
    git_remote: @import("git_remote_host.zig").State = .{},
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
    recent: ?struct { history: *@import("recent_projects.zig").History, dir: std.Io.Dir } = null,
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
    git_history_request: @import("git_history_host.zig").State = .{},
    image: ?ui.Pixmap = null,
    markdown_doc: ?markdown.Document = null,
    highlights: ?[]settings.HighlightSpan = null,
    draft_syntax: @import("draft_syntax.zig").State = .{},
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
        self.git_history_request.avatars.beforeFrame(self);
        editor.beforeFrame(self);
        self.draft_syntax.update(self);
        self.debugger.beforeFrame(self);
        self.embedded_tasks.beforeFrame(self);
        @import("general_updates.zig").refresh(self);
        coding_partners.poll(self);
        if (self.shell.conversation) |chat| {
            chat.agent_available = self.shell.agent_chat_enabled and self.agent.env != null and !self.agent.engine_operation and trust.agentDirectory(self) != null;
            chat.default_backend = self.partners.default_backend;
            chat.sources = self.partners.sources;
            self.agent.receive(chat, &self.config.editor, !self.terminal_fixture);
        }
        agent_chat_host.syncAwake(self);
        if (self.settings_window == null) if (self.model_services) |host| host.beforeFrame(&self.shell.preferences);
        terminal_host.refresh(self);
        const worker = self.worker orelse return;
        defer self.readLanguage();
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
            @import("title_worktree_host.zig").updateTitle(self);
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
        if (update.preview) |preview| {
            if (!self.generation.isCurrent(update.generation) or space.selection == null) return;
            if (preview == .bytes and space.preview == .lines and self.bytes != null and update.preview_linked == space.linked_preview and
                std.mem.eql(u8, preview.bytes, self.bytes.?)) return;
            if (preview == .failure and preview.failure == error.FileNotFound and
                space.preview != .loading and self.config.editor.flag(.close_on_file_delete, null) and !editor.hasUnsavedSelection(self))
            {
                self.language.deselect(&space.lsp);
                self.definition_target = null;
                self.preview_position = null;
                _ = self.document_generation.next();
                self.shell.center.closeDeleted(&self.shell, self.allocator);
                if (self.selected) |path| self.allocator.free(path);
                self.selected = null;
                space.selection = null;
                self.clearPreview();
                space.preview = .none;
                editor.selected(self);
                return;
            }
            _ = self.document_generation.next();
            self.clearPreview();
            space.linked_preview = update.preview_linked;
            space.crlf = preview == .bytes and std.mem.indexOf(u8, preview.bytes, "\r\n") != null;
            const position = self.preview_position;
            self.preview_position = null;
            switch (preview) {
                .failure => |err| {
                    self.language.deselect(&space.lsp);
                    if (self.definition_target != null) space.lsp.notice = .outside;
                    self.definition_target = null;
                    space.preview = switch (err) {
                        error.InvalidUtf8 => .invalid,
                        error.TooLarge => .oversized,
                        else => .failed,
                    };
                },
                .binary => |bytes| {
                    self.definition_target = null;
                    if (space.masked) {
                        space.preview = .none;
                        return;
                    }
                    const decoded = ui.png.decode(self.allocator, bytes) catch |err| {
                        space.preview = switch (err) {
                            error.TooLarge => .oversized,
                            else => .failed,
                        };
                        return;
                    };
                    self.image = decoded;
                    space.preview = .{ .image = .{
                        .image = .{ .w = decoded.w, .h = decoded.h, .pixels = decoded.data },
                        .file_bytes = bytes.len,
                    } };
                },
                .bytes => |bytes| {
                    const lines = lines: {
                        const sample = StartupTiming.measureDocument(self.startup_timing, update.generation, .index);
                        defer sample.end();
                        break :lines self.indexLines(bytes);
                    } catch {
                        space.preview = .failed;
                        self.language.deselect(&space.lsp);
                        self.definition_target = null;
                        return;
                    };
                    self.bytes = bytes;
                    self.lines = lines;
                    update.preview = null;
                    space.preview = .{ .lines = lines };
                    {
                        const sample = StartupTiming.measureDocument(self.startup_timing, update.generation, .highlight);
                        defer sample.end();
                        self.refreshHighlights();
                    }
                    if (self.selected) |path| if (!editor.protected(self, path)) {
                        const ext = std.Io.Dir.path.extension(path);
                        if (std.ascii.eqlIgnoreCase(ext, ".md") or
                            std.ascii.eqlIgnoreCase(ext, ".markdown"))
                        {
                            self.markdown_doc = markdown.Document.init(self.allocator);
                            if (self.markdown_doc.?.replace(withoutBom(bytes))) {
                                space.markdown_doc = &self.markdown_doc.?;
                            } else |_| {
                                self.markdown_doc.?.deinit();
                                self.markdown_doc = null;
                                self.log.warn("app.workspace.markdown_unavailable", .{});
                            }
                        }
                    };
                    {
                        const sample = StartupTiming.measureDocument(self.startup_timing, update.generation, .editor);
                        defer sample.end();
                        editor.openSelected(self);
                    }
                    self.draft_syntax.update(self);
                    if (position) |point| {
                        space.jumpToWithCenter(point.line, point.column, point.center);
                    } else if (self.definition_target == null) file_view.restore(self);
                },
            }
        }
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
        @import("settings_document_host.zig").afterFrame(self);
        agent_chat_host.dictate(self);
        const prompting = trust.handle(self);
        if (trust.takeBlanket(self)) settings_window.saveGeneral(self, .{ .trust_all_worktrees = true });
        if (trust.takeWindowClose(self)) {
            self.close_approved = true;
            self.window.requestClose();
            return;
        }
        if (prompting) return;
        @import("workspace_code_actions.zig").apply(self);
        editor.afterFrame(self);
        self.debugger.afterFrame(self);
        self.embedded_tasks.afterFrame(self);
        if (locations.handle(self)) return;
        if (self.shell.agent_chat_enabled) if (self.shell.conversation) |chat| {
            if (chat.pendingSubmission() != null and self.workspace_path != null) _ = trust.validateExecutionRoot(self);
            const cwd = trust.agentDirectory(self);
            self.agent.refreshCatalog(chat, if (cwd != null) self.agent_home else null, self.io, self.window.waker());
            const source = if (cwd != null) if (chat.pendingSubmission()) |request| self.agentSource(request) else null else null;
            agent_chat_host.syncTrace(self);
            if (self.agent.handle(chat, cwd, if (self.workspace_path != null) self.workspace_trust.inode else null, self.io, self.window.waker(), source)) {
                if (source) |selection| self.model_services.?.service.advanceKey(selection.id);
            }
        };
        agent_chat_host.syncAwake(self);
        terminal_host.applyIntents(self);
        self.applyExtensionRequest();
        search_host.handle(self);
        file_scan.handle(self);
        @import("git_actions_host.zig").handle(self);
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
        if (space.open_request == null) {
            const ctx = self.languageContext();
            if (space.lsp.definition != null) space.clearDefinitionResults();
            const stale_definition = space.lsp.definition != null and !definitions.sourceCurrent(self, ctx);
            if (stale_definition) space.lsp.definition = null;
            definitions.pick(self, ctx);
            self.language.afterFrame(&space.lsp, self.languageContext());
            if (stale_definition and ctx.allowed) {
                space.lsp.notice = .changed;
                ctx.waker.wake();
            }
        }
        const requested = space.open_request orelse return;
        space.open_request = null;
        const source = space.open_source;
        space.open_source = .direct;
        const position = self.shell.preview_position;
        self.shell.preview_position = null;
        self.openPreviewFrom(requested, null, source);
        if (space.preview == .loading) {
            self.preview_position = position;
        } else if (position) |point| {
            if (space.preview == .lines) space.jumpToWithCenter(point.line, point.column, point.center);
        }
    }

    fn agentSource(self: *Workbench, request: @import("autocode_shell").Conversation.Submission) ?managed.Selection {
        const host = self.model_services orelse return null;
        if (request.model) |model| if (model.provider != null) return null;
        const model_id = if (request.model) |model| model.id else null;
        const source = host.service.source(request.source orelse return null, model_id) orelse return null;
        if (request.effort) |effort| {
            if (source.efforts & (@as(u8, 1) << @backingInt(effort)) == 0) return null;
        }
        return .{
            .dir = self.config_dir orelse return null,
            .id = source.id,
            .name = source.name,
            .url = source.url,
            .model = source.model,
            .key = source.key,
            .protocol = source.protocol,
            .reasoning = source.reasoning,
        };
    }

    fn languageContext(self: *Workbench) lsp.Controller.Context {
        const space = &self.shell.workspace;
        const private = space.edit_private or space.linked_preview;
        const draft = if (!private and !space.edit_read_only) space.edit else null;
        const stamp: @TypeOf(self.language_edit) = if (draft) |edit|
            .{ .generation = space.edit_generation, .revision = edit.revision }
        else
            null;
        if (!std.meta.eql(self.language_edit, stamp)) {
            self.language_edit = stamp;
            _ = self.document_generation.next();
        }
        return .{
            .gpa = self.allocator,
            .io = self.io,
            .waker = self.window.waker(),
            .logger = self.log,
            .trace_clock = base.log.ioMonotonicClock(&self.io),
            .format_trace = if (self.editor.pending_format) |*pending| .{ .token = pending.token, .parent = pending.span.context() } else null,
            .root = trust.executionRoot(self),
            .root_inode = self.workspace_trust.inode,
            .allowed = trust.executionAllowed(self) and !private,
            .server = if (!private) if (space.language_name) |name| self.config.languageServer(name) else null else null,
            .path = if (private) null else self.selected,
            .text = if (draft) |edit| edit.text() else if (!private and space.preview == .lines)
                if (self.bytes) |bytes| withoutBom(bytes) else null
            else
                null,
            .generation = self.document_generation.value,
            .revision = if (draft) |edit| edit.revision else null,
            .diagnostics_max_severity = self.config.editor.choice(settings.editor.DiagnosticSeverity, .diagnostics_max_severity, null),
            .now_ms = self.window.ctx.time_ms,
            .diagnostics_pull = self.config.editor.flag(.diagnostics_lsp_pull_enabled, null),
            .diagnostics_pull_ms = @intFromFloat(self.config.editor.number(.diagnostics_lsp_pull_debounce_ms, null)),
            .definition_fallback = self.config.editor.choice(definitions.Fallback, .go_to_definition_fallback, null) == .find_all_references,
            .diagnostics_include_warnings = self.config.editor.flag(.diagnostics_include_warnings, null),
        };
    }

    fn readLanguage(self: *Workbench) void {
        const space = &self.shell.workspace;
        const ctx = self.languageContext();
        definitions.invalidate(self, ctx);
        var storage: [32 * 1024]u8 = undefined;
        if (self.language.beforeFrame(&space.lsp, ctx, &storage)) |nav| {
            definitions.collect(self, ctx.generation, nav);
        }
        if (space.preview != .lines) return;
        const target = self.definition_target orelse return;
        self.definition_target = null;
        definitions.apply(self, target);
    }

    /// Queues a workspace-relative preview on the current worker; copies the path.
    pub fn openPreview(self: *Workbench, requested: []const u8, target: ?definitions.Pending) void {
        self.openPreviewFrom(requested, target, .direct);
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

    pub fn openPreviewFrom(self: *Workbench, requested: []const u8, target: ?definitions.Pending, source: @import("autocode_shell").PreviewSource) void {
        const space = &self.shell.workspace;
        const worker = self.worker orelse return;
        const sample = StartupTiming.measure(self.startup_timing, .preview_request);
        defer sample.end();
        file_view.remember(self);
        if (target == null) {
            space.clearDefinitionResults();
            self.definition_target = null;
        }
        if (target == null and self.config.general.reveal_if_open and space.preview == .lines and
            self.selected != null and std.mem.eql(u8, self.selected.?, requested))
        {
            self.shell.center.openDocument(&self.shell, self.allocator, requested, source);
            if (space.lsp.status == .failed) self.language.reset(&space.lsp, self.allocator);
            if (!self.shell.workspace_open) {
                space.view_epoch +%= 1;
                space.view_revision = null;
                file_view.restore(self);
            }
            self.shell.center.zoomed = false;
            self.shell.revealWorkspace();
            self.window.waker().wake();
            return;
        }
        space.clearNavigation();
        self.preview_position = null;
        self.shell.path_notice = null;
        const path = self.allocator.dupe(u8, requested) catch {
            space.preview = .failed;
            self.log.err("app.workspace.select_failed", .{ .code = base.Code.out_of_memory });
            self.window.waker().wake();
            return;
        };
        self.shell.center.openDocument(&self.shell, self.allocator, path, source);
        const generation = self.generation.next();
        self.language.deselect(&space.lsp);
        self.definition_target = target;
        // Layout nodes can retain the selected path between frames. The document heading
        // takes a frame-owned copy, while preview bytes remain owned until the next build.
        if (self.selected) |old| self.allocator.free(old);
        self.selected = path;
        self.clearHighlights();
        space.selection = path;
        space.outline_field_id = null;
        _ = space.autoRevealSelection(self.allocator);
        space.show_source = !self.config.editor.flag(.open_markdown_in_preview, null);
        space.preview = .loading;
        self.shell.revealWorkspace();
        editor.selected(self);
        worker.select(path, generation) catch {
            space.preview = .failed;
            self.definition_target = null;
        };
        self.window.waker().wake();
    }

    /// Runs between frames, so the modal folder chooser never re-enters a frame build.
    fn applyExtensionRequest(self: *Workbench) void {
        const page = &self.shell.extensions;
        if (self.extensions == null) return;
        const request = page.requested orelse return;
        page.requested = null;
        const locale = self.shell.locale;
        var picked: ?[]u8 = null;
        defer if (picked) |path| self.allocator.free(path);
        if (request == .import) {
            const logging = @import("operation_log.zig");
            var span = logging.start(self.log, &self.io, "app.extensions.change_started");
            const guard = span.context().trace.associatePanic();
            defer guard.restore();
            picked = self.window.pickPath(self.allocator, locale.text(.ext_import_title), .folder) catch |err| {
                span.finish("app.extensions.change_finished", logging.failure(err, .unavailable), .{ .operation = std.meta.activeTag(request) });
                page.notice = locale.text(.ext_action_failed);
                self.window.waker().wake();
                return;
            };
            const outcome: base.log.Outcome = if (picked == null or self.window.closed) .{ .failure = .canceled } else self.changeExtensionImpl(request, picked);
            span.finish("app.extensions.change_finished", outcome, .{ .operation = std.meta.activeTag(request) });
            return;
        }
        self.changeExtension(request, picked);
    }

    /// Applies the same import path after the folder dialog or in a hidden-window check.
    pub fn changeExtension(
        self: *Workbench,
        request: @import("autocode_shell").extensions_page.Request,
        picked: ?[]const u8,
    ) void {
        const logging = @import("operation_log.zig");
        var span = logging.start(self.log, &self.io, "app.extensions.change_started");
        const guard = span.context().trace.associatePanic();
        defer guard.restore();
        const outcome = self.changeExtensionImpl(request, picked);
        span.finish("app.extensions.change_finished", outcome, .{ .operation = std.meta.activeTag(request) });
    }

    fn changeExtensionImpl(self: *Workbench, request: @import("autocode_shell").extensions_page.Request, picked: ?[]const u8) base.log.Outcome {
        if (request == .import and picked == null) return .{ .failure = .canceled };
        const host = self.extensions orelse return .{ .failure = .unavailable };
        const page = &self.shell.extensions;
        const locale = self.shell.locale;
        defer self.window.waker().wake();
        if (request == .revoke_lsp) {
            self.language.revoke(&self.shell.workspace.lsp, self.allocator, self.io, request.revoke_lsp) catch |err| {
                page.notice = locale.text(.lsp_failed);
                return @import("operation_log.zig").failure(err, .unavailable);
            };
            page.notice = locale.text(.lsp_revoked);
            return .success;
        }
        const result = host.handle(page, locale, request, picked) orelse return .{ .failure = .unavailable };
        const next = result.config;
        const picker = &self.shell.theme_picker;
        const confirmed = picker.confirmedName();
        const icon_picker = &self.shell.icon_picker;
        const confirmed_icons = icon_picker.confirmedName();
        self.replaceConfig(next);
        // Discovering a previously unavailable configured theme is not confirmation.
        if (request == .import or request == .install) {
            if (!std.mem.eql(u8, confirmed, picker.confirmedName())) {
                picker.choice = .{ .named = confirmed };
                picker.rebindChoice();
                settings_window.settingsChanged(self);
            }
            if (!std.mem.eql(u8, confirmed_icons, icon_picker.confirmedName())) {
                icon_picker.choice = .{ .named = confirmed_icons };
                icon_picker.rebindChoice();
                _ = file_icons.sync(self);
            }
        }
        if (page.notice == null) page.notice = locale.text(.ext_applied);
        if (result.theme) |theme| {
            const select = if (theme.has_colors) &self.shell.theme_picker else &self.shell.icon_picker;
            if (!theme.has_colors) self.shell.showProjectSidebar();
            if (!select.openPackage(theme.id())) page.notice = locale.text(.ext_themes_unavailable);
        }
        return .success;
    }

    /// Moves the new snapshot into the live slot and rebinds every borrowed consumer.
    pub fn replaceConfig(self: *Workbench, next: settings.Config) void {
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
        self.refreshHighlights();
        settings_window.settingsChanged(self);
        editor.beforeFrame(self);
    }

    fn refreshHighlights(self: *Workbench) void {
        self.clearHighlights();
        const space = &self.shell.workspace;
        if (space.preview != .lines) return;
        const bytes = withoutBom(self.bytes orelse return);
        const path = self.selected orelse return;
        if (editor.protected(self, path)) return;
        const entry = self.config.matchLanguage(path) orelse return;
        space.language_name = entry.definition.name;
        const query = entry.query orelse return;
        const spans = query.highlight(self.allocator, self.io, bytes) catch {
            self.log.warn("app.workspace.highlights_unavailable", .{});
            return;
        };
        self.highlights = spans;
        space.source = bytes;
        space.source_spans = spans;
    }

    fn clearHighlights(self: *Workbench) void {
        const space = &self.shell.workspace;
        self.draft_syntax.clear(self);
        space.language_name = null;
        space.source = "";
        space.source_spans = &.{};
        if (self.highlights) |spans| self.allocator.free(spans);
        self.highlights = null;
    }

    /// Clears parsed preview resources before replacing the source bytes or the project.
    pub fn clearPreview(self: *Workbench) void {
        self.clearHighlights();
        self.shell.workspace.clearNavigation();
        self.shell.workspace.linked_preview = false;
        if (self.git_marks) |marks| self.allocator.free(marks);
        self.git_marks = null;
        self.shell.workspace.git_markers = null;
        self.shell.workspace.clearBlame();
        self.shell.workspace.markdown_doc = null;
        if (self.markdown_doc) |*doc| doc.deinit();
        self.markdown_doc = null;
        if (self.image) |*image| image.deinit(self.allocator);
        if (self.shell.workspace.preview == .image) self.shell.workspace.preview = .none;
        self.image = null;
        if (self.lines) |lines| self.allocator.free(lines);
        if (self.bytes) |bytes| self.allocator.free(bytes);
        self.lines = null;
        self.bytes = null;
    }

    fn indexLines(self: *Workbench, bytes: []const u8) std.mem.Allocator.Error![][]const u8 {
        const content = withoutBom(bytes);
        var parts: definition_position.Lines = .{ .remaining = content };
        var count: usize = 0;
        if (content.len != 0) while (parts.next()) |_| {
            count += 1;
        };
        const lines = try self.allocator.alloc([]const u8, count);
        parts = .{ .remaining = content };
        for (lines) |*line| line.* = parts.next().?.text;
        return lines;
    }
};

fn withoutBom(bytes: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, bytes, "\xef\xbb\xbf")) bytes[3..] else bytes;
}

test "operation log records extension success, failure and cancellation without package names" {
    const t = std.testing;
    const io = t.io;
    var target = t.tmpDir(.{});
    defer target.cleanup();
    var config = try settings.Config.load(t.allocator, io, target.dir);
    defer config.deinit();
    var host = ExtensionHost.init(t.allocator, io, target.dir);
    defer host.deinit();
    var sink = base.MemorySink.init(t.allocator, io);
    defer sink.deinit();
    var text = try ui.FakeText.init(t.allocator);
    defer text.deinit();
    var window: ui.platform.Window = undefined;
    var app: Workbench = .{ .allocator = t.allocator, .config = &config, .config_dir = target.dir, .window = &window, .io = io, .log = .init(sink.sink(), base.log.ioClock(&io), .info), .extensions = &host };
    try window.init(t.allocator, text.system(), ui.View.init(&app.shell, Shell.view), .{ .visible = false, .gpu = null });
    defer window.deinit();
    defer app.deinit();

    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try std.Io.Dir.cwd().realPathFile(t.io, "examples/extensions/zig", &path);
    app.changeExtension(.import, path[0..len]);
    try t.expect(app.config.matchLanguage("sample.zig") != null);
    app.changeExtension(.{ .install = "unlisted-private-package" }, null);
    app.changeExtension(.import, null);
    try @import("operation_log.zig").expectTerminals(&sink, "app.extensions.change_finished", &.{ "ok", "failed", "canceled" }, "unlisted-private-package");
}
