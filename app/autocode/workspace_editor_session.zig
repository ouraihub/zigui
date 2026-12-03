//! Editor journals and startup session metadata.
const std = @import("std");
const Workbench = @import("workbench.zig").Workbench;
const files = @import("autocode_project").editor_file;
const recovery = @import("workspace_recovery.zig");
const private = @import("workspace_private.zig").private;
const backing = @import("workspace_editor_buffer.zig");
const Buffer = backing.Buffer;
const normalize = backing.normalize;
const report = @import("workspace_editor.zig").report;

pub fn loadDrafts(app: *Workbench) !void {
    const state = &app.editor;
    if (state.recovery_loaded or !app.config.general.restore_unsaved_buffers) return;
    state.recovery_attempted = true;
    const root = app.workspace_path orelse return;
    const config = app.config_dir orelse return error.NoRecoveryDirectory;
    if (state.lease == null) state.lease = try .open(app.io, config, root);
    if (try state.lease.?.read(app.allocator, app.io, config)) |journal| {
        defer journal.deinit();
        var candidates: std.ArrayList(Buffer) = .empty;
        defer {
            for (candidates.items) |*candidate| candidate.deinit(app.allocator);
            candidates.deinit(app.allocator);
        }
        var prune = false;
        for (journal.value.drafts) |data| {
            const is_private = private(app.config.general, data.path);
            prune = prune or is_private;
            const disk = files.read(app.allocator, app.io, root, data.path) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => null, // Missing or unsafe on disk: recover text, but refuse Save.
            };
            // A prior save may have completed just before journal cleanup or crash.
            var disk_crlf = false;
            var disk_has_eol = false;
            if (disk) |snapshot| {
                defer app.allocator.free(snapshot.bytes);
                const format = try normalize(app.allocator, snapshot.bytes);
                defer app.allocator.free(format.text);
                disk_crlf = format.crlf;
                disk_has_eol = std.mem.indexOfScalar(u8, format.text, '\n') != null;
                if (format.bom == data.bom and format.crlf == data.crlf and std.mem.eql(u8, format.text, data.text)) {
                    prune = true;
                    continue;
                }
            }
            if (state.find(data.path)) |i| {
                const old = &state.buffers.items[i];
                if (old.dirty or old.value.revision != old.revision) return error.RecoveryMergeConflict;
            }
            if (candidates.items.len == recovery.max_drafts) return error.RecoveryMergeConflict;
            var candidate = try Buffer.init(app.allocator, data, null, state.nextGeneration());
            if (disk) |snapshot| if (std.mem.eql(u8, &snapshot.version.hash, &data.base)) {
                candidate.identity = snapshot.version;
                candidate.existing_eol = disk_has_eol;
                candidate.crlf = disk_crlf;
            };
            errdefer candidate.deinit(app.allocator);
            candidate.dirty = true;
            candidate.changed_at = app.window.ctx.time_ms;
            candidate.published = true;
            candidate.journaled = !is_private;
            try candidates.append(app.allocator, candidate);
        }
        var extra: usize = 0;
        for (candidates.items) |candidate| {
            if (state.find(candidate.path) == null) extra += 1;
        }
        if (state.buffers.items.len + extra > recovery.max_drafts) return error.RecoveryMergeConflict;
        try state.buffers.ensureUnusedCapacity(app.allocator, extra);
        for (candidates.items) |candidate| {
            if (state.find(candidate.path)) |i| {
                state.buffers.items[i].deinit(app.allocator);
                state.buffers.items[i] = candidate;
            } else state.buffers.appendAssumeCapacity(candidate);
        }
        if (candidates.items.len != 0) app.shell.workspace.edit_note = .recovered;
        candidates.clearRetainingCapacity();
        state.journal_dirty = state.journal_dirty or prune;
    }
    state.recovery_loaded = true;
}

pub fn flush(app: *Workbench) !void {
    const state = &app.editor;
    if (!state.recovery_loaded) return;
    const enabled = app.config.general.restore_unsaved_buffers;
    for (state.buffers.items) |*buffer| {
        const allowed = enabled and !private(app.config.general, buffer.path);
        if ((buffer.published and (!allowed or !buffer.dirty)) or (buffer.dirty and allowed and !buffer.journaled)) state.journal_dirty = true;
    }
    if (state.journal_dirty) try persist(app, null);
}

pub fn persist(app: *Workbench, omit: ?usize) !void {
    const state = &app.editor;
    if (!state.recovery_loaded) return;
    var docs: [recovery.max_drafts]recovery.Draft = undefined;
    var len: usize = 0;
    const enabled = app.config.general.restore_unsaved_buffers;
    for (state.buffers.items, 0..) |*buffer, i| {
        if (!enabled or i == omit or !buffer.dirty or private(app.config.general, buffer.path)) continue;
        docs[len] = buffer.record();
        len += 1;
    }
    try state.lease.?.publish(app.io, app.config_dir.?, docs[0..len]);
    for (state.buffers.items, 0..) |*buffer, i| {
        buffer.published = enabled and i != omit and buffer.dirty and !private(app.config.general, buffer.path);
        buffer.journaled = buffer.published;
    }
    state.journal_dirty = false;
}

pub fn remember(app: *Workbench) void {
    const state = &app.editor;
    if (!state.write_startup or state.startup_loading) return;
    if (app.shell.active_tab == .keymap or app.shell.active_tab == .settings_file) return;
    const config = app.config_dir orelse return;
    const path = if (app.selected) |s| if (app.workspace_path != null and files.validRelative(s)) s else null else null;
    const pane: @FieldType(recovery.Startup, "pane") = switch (app.shell.active_tab) {
        .workspace => .document,
        .overview => .launchpad,
        else => .conversation,
    };
    const previous = state.last_selected;
    const document_open = app.shell.workspace_open and path != null;
    if (!state.startup_dirty and state.last_pane == pane and state.last_doc_open == document_open and
        (if (previous) |old| if (path) |now| recovery.samePath(old, now) else false else path == null)) return;
    const owned = if (path) |s| app.allocator.dupe(u8, s) catch {
        report(app, .startup_state_failed);
        return;
    } else null;
    recovery.saveStartup(app.io, config, .{
        .last_workspace = state.last_workspace,
        .session_root = app.workspace_path,
        .selected = path,
        .document_open = document_open,
        .pane = pane,
    }) catch {
        if (owned) |s| app.allocator.free(s);
        report(app, .startup_state_failed);
        return;
    };
    if (previous) |s| app.allocator.free(s);
    state.last_selected = owned;
    state.last_pane = pane;
    state.last_doc_open = document_open;
    state.startup_dirty = false;
}

pub fn restore(app: *Workbench) void {
    const config = app.config_dir orelse return;
    const state = &app.editor;
    state.startup_loading = true;
    defer state.startup_loading = false;
    const saved = recovery.loadStartup(app.allocator, app.io, config) catch blk: {
        report(app, .startup_state_failed);
        state.write_startup = false; // Do not overwrite unreadable startup data.
        break :blk null;
    };
    defer if (saved) |record| record.deinit();
    const data = if (saved) |record| record.value else recovery.Startup{};
    if (data.last_workspace) |root| {
        const owned = app.allocator.dupe(u8, root) catch {
            report(app, .startup_state_failed);
            return;
        };
        if (state.last_workspace) |old| app.allocator.free(old);
        state.last_workspace = owned;
    }
    switch (app.config.general.restore_on_startup) {
        .last_workspace => if (data.last_workspace) |root| app.open(root),
        .last_session => {
            if (data.session_root) |root| {
                app.open(root);
                if (app.workspace_path != null) if (data.selected) |path| {
                    app.openPreview(path, null);
                    if (!data.document_open) app.shell.hideWorkspace();
                };
            }
            if (data.pane == .launchpad) app.shell.active_tab = .overview;
            if (data.pane == .conversation and app.shell.hasChatTab()) app.shell.active_tab = .chat;
        },
        .empty_tab => app.shell.hideWorkspace(),
        .launchpad => {
            app.shell.hideWorkspace();
            app.shell.active_tab = .overview;
            app.shell.showProjectSidebar();
        },
    }
    if (app.workspace_path == null) {
        state.last_doc_open = false;
        state.last_pane = switch (app.shell.active_tab) {
            .overview => .launchpad,
            .workspace => .document,
            else => .conversation,
        };
    }
    // Surface recovered drafts even when the last layout had no file tab.
    if (app.workspace_path != null and app.selected == null and state.buffers.items.len != 0) {
        app.openPreview(state.buffers.items[0].path, null);
        app.shell.workspace.edit_note = .recovered;
    }
}
