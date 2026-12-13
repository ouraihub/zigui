//! UI-thread owner of editable buffers. Preview worker updates never replace drafts.
const std = @import("std");
const settings = @import("autocode_settings_contract");
const Workbench = @import("../../workbench.zig").Workbench;
const Workspace = @import("autocode_shell").Workspace;
const files = @import("autocode_project").editor_file;
const recovery = @import("workspace_recovery.zig");
const trust = @import("../workspace/workspace_trust.zig");
const Allocator = std.mem.Allocator;
const backing = @import("workspace_editor_buffer.zig");
const Buffer = backing.Buffer;
const save = @import("workspace_editor_save.zig");
const session = @import("workspace_editor_session.zig");
const private = @import("../workspace/workspace_private.zig").private;
const prettier = @import("workspace_prettier.zig");

pub const State = struct {
    buffers: std.ArrayList(Buffer) = .empty,
    paths: [recovery.max_drafts][]const u8 = undefined,
    lease: ?recovery.Lease = null,
    recovery_loaded: bool = false,
    journal_dirty: bool = false,
    next_generation: usize = 0,
    recovery_attempted: bool = false,
    last_workspace: ?[]u8 = null,
    startup_dirty: bool = false,
    startup_loading: bool = false,
    write_startup: bool = true,
    last_pane: @FieldType(recovery.Startup, "pane") = .conversation,
    last_doc_open: bool = false,
    last_selected: ?[]u8 = null,
    focused_generation: ?usize = null,
    window_active: bool = false,
    pending_format: ?struct { generation: usize, revision: u64, started_at: u64, token: u64, autosave: bool, external: bool, span: @import("zigui_base").log.Span } = null,
    prettier_job: ?*prettier.Job = null,
    format_token: u64 = 0,
    open_attempted: bool = false,

    pub fn cancelPendingFormat(self: *State) void {
        if (self.pending_format) |*pending| {
            if (pending.external) self.prettier_job.?.cancel();
            pending.span.finish("app.editor.save_finished", .{ .failure = .canceled }, .{ .autosave = pending.autosave });
        }
        self.pending_format = null;
    }

    pub fn deinit(self: *State, gpa: Allocator) void {
        self.cancelPendingFormat();
        if (self.prettier_job) |job| {
            job.cancel();
            job.deinit();
        }
        for (self.buffers.items) |*buffer| buffer.deinit(gpa);
        self.buffers.deinit(gpa);
        if (self.last_workspace) |root| gpa.free(root);
        if (self.last_selected) |path| gpa.free(path);
    }

    pub fn find(self: *const State, path: []const u8) ?usize {
        for (self.buffers.items, 0..) |buffer, i| if (recovery.samePath(path, buffer.path)) return i;
        return null;
    }

    fn remove(self: *State, gpa: Allocator, i: usize) void {
        var old = self.buffers.orderedRemove(i);
        old.deinit(gpa);
    }

    pub fn nextGeneration(self: *State) usize {
        self.next_generation +%= 1;
        return self.next_generation;
    }
};

pub fn protected(app: *const Workbench, path: []const u8) bool {
    return app.config.general.redact_private_values and private(app.config.general, path);
}

pub fn report(app: *Workbench, notice: @import("autocode_i18n").Message) void {
    if (app.shell.path_notice == notice) return;
    app.shell.path_notice = notice;
    app.log.warn("app.workspace.editor_state_unavailable", .{});
    app.window.waker().wake();
}

fn projectView(app: *Workbench) void {
    const state = &app.editor;
    const space = &app.shell.workspace;
    var len: usize = 0;
    for (state.buffers.items) |*buffer| if (buffer.dirty) {
        state.paths[len] = buffer.path;
        len += 1;
    };
    space.drafts = state.paths[0..len];
    const path = app.selected orelse {
        space.edit_memory_only = false;
        space.masked = false;
        space.edit = null;
        space.edit_dirty = false;
        space.edit_enabled = false;
        space.edit_private = false;
        space.edit_read_only = true;
        space.language_name = null;
        space.compare_draft = false;
        return;
    };
    space.masked = protected(app, path);
    space.edit_private = private(app.config.general, path);
    space.language_name = if (app.config.matchLanguage(path)) |entry| entry.definition.name else null;
    space.edit_enabled = trust.executionAllowed(app) and files.validRelative(path) and app.workspace_path != null and !space.masked and !space.linked_preview;
    space.edit_read_only = !space.edit_enabled;
    if (state.find(path)) |i| {
        const buffer = &state.buffers.items[i];
        if (space.edit_generation != buffer.generation) space.compare_draft = false;
        // Keep dirty drafts reachable for discard even when masking or restriction hides the editor.
        const source = sourceView(app) and (space.preview == .lines or space.preview == .loading);
        space.edit = if ((space.edit_enabled and source) or buffer.dirty) &buffer.value else null;
        space.edit_memory_only = buffer.dirty and !buffer.journaled;
        space.edit_dirty = buffer.dirty;
        space.edit_generation = buffer.generation;
        if (!buffer.dirty) space.compare_draft = false;
    } else {
        space.compare_draft = false;
        space.edit = null;
        space.edit_memory_only = false;
        space.edit_dirty = false;
    }
}

fn sourceView(app: *const Workbench) bool {
    const space = &app.shell.workspace;
    return space.markdown_doc == null or space.show_source;
}

/// Called after the host installs a preview (including watch updates), or rebuilds it.
pub fn openSelected(app: *Workbench) void {
    collectChanges(app);
    app.editor.open_attempted = false;
    openSource(app) catch |err| save.saveError(&app.shell.workspace, err);
    projectView(app);
}

fn openSource(app: *Workbench) !void {
    const state = &app.editor;
    const space = &app.shell.workspace;
    const path = app.selected orelse return;
    const root = app.workspace_path orelse return;
    if (space.preview != .lines or space.linked_preview or !sourceView(app) or protected(app, path) or
        !files.validRelative(path) or !trust.executionAllowed(app)) return;
    const bytes = app.bytes orelse return;
    state.open_attempted = true;
    if (!files.validText(bytes)) return;
    const index = state.find(path);
    const hash = files.digest(bytes);
    if (index) |i| {
        const existing = &state.buffers.items[i];
        if (existing.dirty or std.mem.eql(u8, &hash, &existing.base)) return;
    } else if (state.buffers.items.len == recovery.max_drafts) return error.TooManyDrafts;
    if (!trust.validateExecutionRoot(app)) return error.RestrictedWorkspace;
    const disk = try files.read(app.allocator, app.io, root, path);
    defer app.allocator.free(disk.bytes);
    if (!std.mem.eql(u8, &hash, &disk.version.hash)) return error.Conflict;
    const text = try backing.normalize(app.allocator, bytes);
    defer app.allocator.free(text.text);
    var buffer = try Buffer.init(app.allocator, .{ .path = path, .text = text.text, .base = hash, .bom = text.bom, .crlf = text.crlf }, disk.version, state.nextGeneration());
    errdefer buffer.deinit(app.allocator);
    buffer.normalized_base = files.digest(text.text);
    buffer.existing_eol = std.mem.indexOfScalar(u8, text.text, '\n') != null;
    if (index) |i| {
        const existing = &state.buffers.items[i];
        // Carry pending journal cleanup across a clean refresh.
        buffer.published = existing.published;
        existing.deinit(app.allocator);
        existing.* = buffer;
    } else try state.buffers.append(app.allocator, buffer);
}

pub fn beforeFrame(app: *Workbench) void {
    const picker = &app.shell.navigation;
    if (picker.search == .result) for (picker.search.result.hits) |hit| {
        if (!protected(app, hit.path)) continue;
        picker.picked_hit = null;
        picker.clearSearch(); // Config changed after those results were accepted.
        break;
    };
    if (!app.editor.open_attempted) openSource(app) catch |err| save.saveError(&app.shell.workspace, err);
    projectView(app);
    const prefs = &app.config.editor;
    const space = &app.shell.workspace;
    space.autosave_wait = null;
    if (trust.executionAllowed(app) and prefs.choice(settings.editor.Autosave, .autosave, null) == .after_delay) {
        const delay: u64 = @intFromFloat(prefs.number(.autosave_delay, null));
        for (app.editor.buffers.items) |buffer| {
            if (!buffer.dirty or buffer.autosave_failed or protected(app, buffer.path)) continue;
            if (app.editor.pending_format) |pending| {
                if (pending.generation == buffer.generation and pending.revision == buffer.value.revision) continue;
            }
            const remaining: u32 = @intCast(@max(16, delay -| (app.window.ctx.time_ms -| buffer.changed_at)));
            space.autosave_wait = @min(space.autosave_wait orelse remaining, remaining);
        }
    }
    if (app.editor.pending_format) |pending| {
        const delay: u32 = @intCast(@max(16, prettier.timeout_ms -| (app.window.ctx.time_ms -| pending.started_at)));
        space.autosave_wait = @min(space.autosave_wait orelse delay, delay);
    }
}

pub fn afterFrame(app: *Workbench) void {
    const state = &app.editor;
    if (!app.config.general.restore_unsaved_buffers) state.recovery_attempted = false;
    if (app.workspace_path != null and app.config_dir != null and !state.recovery_attempted) {
        session.loadDrafts(app) catch report(app, .draft_recovery_failed);
    }
    if (state.recovery_attempted and !state.recovery_loaded and app.shell.path_notice == null)
        report(app, .draft_recovery_failed);
    collectChanges(app);
    const space = &app.shell.workspace;
    if (space.edit_action) |action| {
        space.edit_action = null;
        perform(app, action) catch |err| {
            save.saveError(space, err);
        };
        app.window.waker().wake();
    }
    save.processPendingFormat(app);
    save.autosave(app);

    if (space.draft_request) |path| {
        space.draft_request = null;
        // A save or discard in this build may have removed the clicked row.
        for (state.buffers.items) |buffer| if (buffer.path.ptr == path.ptr) {
            app.openPreview(buffer.path, null);
            break;
        };
    }
    // Run after intents too: save/discard removes the corresponding journal row.
    if (app.shell.path_notice == .drafts_blocked) {
        for (state.buffers.items) |buffer| {
            if (buffer.dirty and !buffer.journaled) break;
        } else app.shell.path_notice = null;
    }
    if (session.flush(app)) |_| {
        if (state.recovery_loaded and app.shell.path_notice == .draft_recovery_failed) app.shell.path_notice = null;
    } else |_| report(app, .draft_recovery_failed);
    projectView(app);
    session.remember(app);
}

fn collectChanges(app: *Workbench) void {
    for (app.editor.buffers.items) |*buffer| {
        if (buffer.revision == buffer.value.revision) continue;
        buffer.revision = buffer.value.revision;
        buffer.changed_at = app.window.ctx.time_ms;
        buffer.autosave_failed = false;
        buffer.dirty = if (buffer.normalized_base) |base| !std.mem.eql(u8, &base, &files.digest(buffer.value.text())) else true;
        buffer.journaled = false;
        app.editor.journal_dirty = app.editor.journal_dirty or buffer.published or
            (app.config.general.restore_unsaved_buffers and !private(app.config.general, buffer.path));
        app.shell.workspace.confirm_discard = false;
        if (app.shell.workspace.edit_note != .invalid_edit) app.shell.workspace.edit_note = null;
        app.window.waker().wake();
    }
}

fn perform(app: *Workbench, action: Workspace.EditAction) !void {
    const state = &app.editor;
    const space = &app.shell.workspace;
    const path = app.selected orelse return error.InvalidPath;
    const root = app.workspace_path orelse return error.InvalidPath;
    if (action != .discard and !trust.validateExecutionRoot(app)) return error.RestrictedWorkspace;
    switch (action) {
        .save => {
            const i = state.find(path) orelse return;
            const buffer = &state.buffers.items[i];
            if (!buffer.dirty) return;
            if (protected(app, path)) return error.RestrictedWorkspace;
            if (save.beginFormatSave(app, buffer, false)) return;
            try save.saveBuffer(app, root, buffer, false, null);
        },
        .discard => {
            const i = state.find(path) orelse return;
            const slot = &state.buffers.items[i];
            // Don't resurrect an explicitly discarded draft after failed cleanup.
            if (slot.published) try session.persist(app, i);
            const was_dirty = slot.dirty;
            state.cancelPendingFormat();
            state.remove(app.allocator, i);
            state.open_attempted = false;
            space.edit_note = if (was_dirty) .discarded else null;
            refreshPreview(app, path);
            if (app.shell.path_notice == .drafts_blocked) app.shell.path_notice = null;
        },
    }
    space.confirm_discard = false;
}

pub fn refreshPreview(app: *Workbench, path: []const u8) void {
    @import("workspace_preview.zig").clearPreview(app);
    app.shell.workspace.preview = .loading;
    if (app.worker) |worker| worker.select(path, app.generation.next()) catch {
        app.shell.workspace.preview = .failed;
    } else app.shell.workspace.preview = .failed;
}

pub fn selected(app: *Workbench) void {
    const state = &app.editor;
    const space = &app.shell.workspace;
    state.cancelPendingFormat();
    collectChanges(app);
    state.open_attempted = false;
    var i: usize = state.buffers.items.len;
    while (i != 0) {
        i -= 1;
        const buffer = &state.buffers.items[i];
        if (!buffer.dirty and !recovery.samePath(buffer.path, app.selected orelse "")) state.remove(app.allocator, i);
    }
    space.confirm_discard = false;
    space.edit_note = null;
    projectView(app);
    session.remember(app);
}

pub fn hasUnsavedSelection(app: *const Workbench) bool {
    const i = app.editor.find(app.selected orelse return false) orelse return false;
    const buffer = &app.editor.buffers.items[i];
    return buffer.dirty or buffer.value.revision != buffer.revision;
}

/// A recoverable draft can be left behind; private, memory-only or failed
/// drafts must be saved or explicitly discarded first.
pub fn canLeave(app: *Workbench) bool {
    collectChanges(app);
    const persisted = if (session.flush(app)) |_| true else |_| false;
    if (!persisted) report(app, .draft_recovery_failed);
    for (app.editor.buffers.items) |*buffer| {
        if (!buffer.dirty or (persisted and app.config.general.restore_unsaved_buffers and buffer.journaled)) continue;
        if (app.selected == null or !recovery.samePath(app.selected.?, buffer.path)) app.openPreview(buffer.path, null);
        app.shell.revealWorkspace();
        app.shell.center.zoomed = false;
        app.shell.workspace.edit_note = if (private(app.config.general, buffer.path)) .private_draft else .memory_only;
        if (persisted) report(app, .drafts_blocked);
        app.window.waker().wake();
        return false;
    }
    session.remember(app);
    return true;
}

/// Called after Worker/root installation. Previous drafts were flushed by canLeave.
pub fn opened(app: *Workbench) void {
    resetProject(app);
    if (app.config_dir != null) session.loadDrafts(app) catch report(app, .draft_recovery_failed);
    if (app.workspace_path) |root| {
        const owned = app.allocator.dupe(u8, root) catch {
            report(app, .startup_state_failed);
            return;
        };
        if (app.editor.last_workspace) |old| app.allocator.free(old);
        app.editor.last_workspace = owned;
    }
    const state = &app.editor;
    state.startup_dirty = true;
    projectView(app);
    session.remember(app);
}

/// Explicit Close Project, not app teardown: retains last_workspace and clears session_root.
pub fn closed(app: *Workbench) void {
    resetProject(app);
    app.editor.startup_dirty = true;
    session.remember(app);
}

fn resetProject(app: *Workbench) void {
    const state = &app.editor;
    for (state.buffers.items) |*buffer| buffer.deinit(app.allocator);
    state.buffers.clearRetainingCapacity();
    if (state.lease) |lease| lease.close(app.io);
    state.lease = null;
    state.recovery_attempted = false;
    state.recovery_loaded = false;
    state.journal_dirty = false;
    state.focused_generation = null;
    state.window_active = false;
    state.open_attempted = false;
    state.cancelPendingFormat();
}

/// Workbench teardown leaves the session metadata intact but releases the lease.
pub fn release(app: *Workbench) void {
    resetProject(app);
}

test {
    _ = @import("workspace_editor_tests.zig");
    _ = @import("../workspace/workspace_private.zig");
}
