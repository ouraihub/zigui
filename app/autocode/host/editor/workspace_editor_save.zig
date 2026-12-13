//! Save, autosave, and asynchronous format-on-save.
const std = @import("std");
const settings = @import("autocode_settings_contract");
const Workbench = @import("../../workbench.zig").Workbench;
const Workspace = @import("autocode_shell").Workspace;
const files = @import("autocode_project").editor_file;
const recovery = @import("workspace_recovery.zig");
const trust = @import("../workspace/workspace_trust.zig");
const private = @import("../workspace/workspace_private.zig").private;
const protected = @import("workspace_editor.zig").protected;
const backing = @import("workspace_editor_buffer.zig");
const Buffer = backing.Buffer;
const save_format = @import("workspace_save_format.zig");
const workspace_format = @import("workspace_format.zig");
const prettier = @import("workspace_prettier.zig");
const refreshPreview = @import("workspace_editor.zig").refreshPreview;
const logging = @import("../logging/operation_log.zig");
const base = @import("zigui_base");
fn formatLanguage(app: *const Workbench, path: []const u8) ?[]const u8 {
    const entry = app.config.matchLanguage(path) orelse return null;
    return entry.definition.name;
}

fn wholeDocumentFormat(app: *const Workbench, lang: ?[]const u8) bool {
    return switch (app.config.editor.choice(settings.editor.FormatOnSave, .format_on_save, lang)) {
        .off, .modifications => false,
        .on, .modifications_if_available => true,
    };
}

pub fn beginFormatSave(app: *Workbench, buffer: *Buffer, is_autosave: bool) bool {
    const lang = formatLanguage(app, buffer.path);
    if (!wholeDocumentFormat(app, lang) or !recovery.samePath(buffer.path, app.selected orelse "") or
        private(app.config.general, buffer.path) or app.shell.workspace.edit_composing) return false;
    // Git range discovery is unavailable; strict modifications mode skips above.
    if (app.editor.pending_format) |*pending| {
        if (pending.generation == buffer.generation and pending.revision == buffer.value.revision) {
            pending.autosave = pending.autosave and is_autosave;
            return true;
        }
        app.editor.cancelPendingFormat();
    }
    const span = logging.create(app.log, &app.io);
    const guard = span.context().trace.associatePanic();
    defer guard.restore();
    const external = if (app.editor.prettier_job == null) if (trust.executionRoot(app)) |root| blk: {
        app.editor.prettier_job = prettier.Job.start(app.allocator, app.io, app.window.waker(), &app.config.editor, buffer.path, lang, root, buffer.value.text(), span.context().trace) catch {
            span.event(.warn, "app.workspace.prettier_unavailable", .{ .code = base.Code.unavailable });
            break :blk false;
        };
        break :blk app.editor.prettier_job != null;
    } else false else false;
    if (!external and app.shell.workspace.lsp.status != .ready) return false;
    span.event(.info, "app.editor.save_started", .{});
    app.editor.format_token +%= 1;
    app.shell.workspace.lsp.format_result = null;
    app.editor.pending_format = .{
        .generation = buffer.generation,
        .revision = buffer.value.revision,
        .started_at = app.window.ctx.time_ms,
        .token = app.editor.format_token,
        .autosave = is_autosave,
        .external = external,
        .span = span,
    };
    if (!external) app.shell.workspace.lsp.format_request = .{
        .kind = .format,
        .position = .{},
        .revision = buffer.value.revision,
        .token = app.editor.format_token,
        .tab_size = @intFromFloat(app.config.editor.number(.tab_size, lang)),
        .insert_spaces = !app.config.editor.flag(.hard_tabs, lang),
    };
    app.window.waker().wake();
    return true;
}

pub fn processPendingFormat(app: *Workbench) void {
    const state = &app.editor;
    defer if (state.prettier_job) |job| {
        if ((state.pending_format == null or !state.pending_format.?.external) and job.complete.load(.acquire)) {
            state.prettier_job = null;
            job.deinit();
        }
    };
    const pending = if (state.pending_format) |*value| value else return;
    const index = for (app.editor.buffers.items, 0..) |*buffer, i| {
        if (buffer.generation == pending.generation) break i;
    } else {
        state.cancelPendingFormat();
        return;
    };
    const buffer = &app.editor.buffers.items[index];
    const space = &app.shell.workspace;
    const lang = formatLanguage(app, buffer.path);
    if (buffer.value.revision != pending.revision or !buffer.dirty or space.open_request != null or
        !recovery.samePath(buffer.path, app.selected orelse "") or private(app.config.general, buffer.path) or space.masked or
        space.edit_composing or !trust.executionAllowed(app))
    {
        state.cancelPendingFormat();
        return;
    }
    const result = app.shell.workspace.lsp.format_result;
    const matching = !pending.external and if (result) |reply| reply.request.kind == .format and
        reply.request.revision == pending.revision and reply.request.token == pending.token else false;
    const timed_out = app.window.ctx.time_ms -| pending.started_at >= prettier.timeout_ms;
    const job = if (pending.external) state.prettier_job.? else null;
    const completed = if (job) |j| j.complete.load(.acquire) else false;
    const allowed = wholeDocumentFormat(app, lang) and if (job) |j| if (trust.executionRoot(app)) |root|
        j.stillAllowed(&app.config.editor, buffer.path, lang, root)
    else
        false else true;
    if (!matching and !completed and !timed_out and allowed) return;
    var owned = pending.*;
    state.pending_format = null;
    const guard = owned.span.context().trace.associatePanic();
    defer guard.restore();
    var outcome: base.log.Outcome = .{ .failure = .canceled };
    defer owned.span.finish("app.editor.save_finished", outcome, .{ .autosave = owned.autosave });
    if (timed_out and !completed and !matching) owned.span.event(.warn, "app.editor.format_timeout", .{ .code = base.Code.timeout });
    defer app.window.waker().wake();
    if (job) |j| if (!completed) j.cancel();
    app.shell.workspace.lsp.format_result = null;
    if (!trust.validateExecutionRoot(app)) return;
    const root = app.workspace_path orelse return;
    const formatted: ?[]u8 = if (allowed and matching) if (result.?.edits) |edits|
        workspace_format.apply(app.allocator, buffer.value.text(), edits) catch {
            outcome = .{ .failure = .invalid_input };
            if (owned.autosave) buffer.autosave_failed = true;
            if (recovery.samePath(buffer.path, app.selected orelse "")) app.shell.workspace.edit_note = .invalid_edit;
            return;
        }
    else
        null else null;
    defer if (formatted) |bytes| app.allocator.free(bytes);
    const external_text = if (job) |j| if (allowed and completed) j.result catch blk: {
        owned.span.event(.warn, "app.workspace.prettier_failed", .{});
        break :blk null;
    } else null else null;
    writeBuffer(app, root, buffer, owned.autosave, external_text orelse formatted, &owned.span) catch |err| {
        outcome = logging.failure(err, .storage);
        if (owned.autosave) {
            buffer.autosave_failed = true;
        }
        if (recovery.samePath(buffer.path, app.selected orelse "")) saveError(&app.shell.workspace, err);
        return;
    };
    outcome = .success;
}

pub fn saveError(space: *Workspace, err: anyerror) void {
    space.edit_note = switch (err) {
        error.Conflict, error.NotRegularFile, error.NotDirectory, error.NotDir, error.SymLinkLoop, error.FileNotFound => .conflict,
        error.TooLarge, error.InvalidUtf8 => .invalid_edit,
        error.RestrictedWorkspace => .restricted,
        error.TooManyDrafts => .limit,
        else => .failed,
    };
}

pub fn saveBuffer(app: *Workbench, root: []const u8, buffer: *Buffer, is_autosave: bool, formatted: ?[]const u8) !void {
    var span = logging.start(app.log, &app.io, "app.editor.save_started");
    const guard = span.context().trace.associatePanic();
    defer guard.restore();
    const result = writeBuffer(app, root, buffer, is_autosave, formatted, &span);
    span.finish("app.editor.save_finished", if (result) |_| .success else |err| logging.failure(err, .storage), .{ .autosave = is_autosave });
    return result;
}

fn writeBuffer(app: *Workbench, root: []const u8, buffer: *Buffer, is_autosave: bool, formatted: ?[]const u8, span: *const base.log.Span) !void {
    // A formatter result may be within the pipe limit but exceed the disk budget
    // once BOM/CRLF are applied. Preserve the user's draft in that case.
    const gpa = app.allocator;
    const lang = if (app.config.matchLanguage(buffer.path)) |entry| entry.definition.name else null;
    const bytes = save_format.encode(gpa, formatted orelse buffer.value.text(), buffer.bom, buffer.crlf, buffer.existing_eol, &app.config.editor, lang) catch |err|
        if (formatted != null and (err == error.TooLarge or err == error.InvalidUtf8))
            try save_format.encode(gpa, buffer.value.text(), buffer.bom, buffer.crlf, buffer.existing_eol, &app.config.editor, lang)
        else
            return err;
    defer gpa.free(bytes);
    const explicit = if (is_autosave) null else try backing.normalize(gpa, bytes);
    defer if (explicit) |saved| gpa.free(saved.text);
    const version = try files.save(gpa, app.io, root, buffer.path, buffer.base, buffer.identity, bytes);
    app.editor.journal_dirty = app.editor.journal_dirty or buffer.published;
    buffer.crlf = std.mem.indexOf(u8, bytes, "\r\n") != null;
    buffer.existing_eol = std.mem.indexOfScalar(u8, bytes, '\n') != null;
    // Autosave deliberately leaves the live text and undo history untouched.
    if (explicit) |saved| {
        const end = buffer.value.text().len;
        const budget = buffer.value.crlf_budget;
        buffer.value.crlf_budget = saved.crlf;
        buffer.value.replace(.{ .start = 0, .end = end }, saved.text, .{ .start = end, .end = end }) catch {
            buffer.value.crlf_budget = budget;
            span.event(.warn, "app.workspace.saved_text_not_applied", .{});
        };
    }
    buffer.revision = buffer.value.revision;
    buffer.base = version.hash;
    buffer.identity = version;
    buffer.normalized_base = files.digest(buffer.value.text());
    buffer.dirty = false;
    buffer.journaled = false;
    if (!recovery.samePath(buffer.path, app.selected orelse "")) return;
    const space = &app.shell.workspace;
    space.edit_note = .saved;
    refreshPreview(app, buffer.path);
}

pub fn autosave(app: *Workbench) void {
    const state = &app.editor;
    const ctx = &app.window.ctx;
    const space = &app.shell.workspace;
    const current: ?usize = if (space.edit_field_id != 0 and ctx.focus == space.edit_field_id) space.edit_generation else null;
    const prior = state.focused_generation;
    const lost_window = state.window_active and !ctx.window_active;
    state.focused_generation = current;
    state.window_active = ctx.window_active;
    const root = app.workspace_path orelse return;
    if (!trust.executionAllowed(app)) return;
    const prefs = &app.config.editor;
    const mode = prefs.choice(settings.editor.Autosave, .autosave, null);
    const delay: u64 = @intFromFloat(prefs.number(.autosave_delay, null));
    for (state.buffers.items) |*buffer| {
        if (!buffer.dirty or buffer.autosave_failed or protected(app, buffer.path)) continue;
        const due = switch (mode) {
            .off => false,
            .after_delay => ctx.time_ms -| buffer.changed_at >= delay,
            .on_focus_change => prior == buffer.generation and (current != prior or lost_window),
            .on_window_change => lost_window,
        };
        if (!due or (space.edit_composing and space.edit_generation == buffer.generation)) continue;
        if (!trust.validateExecutionRoot(app)) return;
        if (beginFormatSave(app, buffer, true)) continue;
        saveBuffer(app, root, buffer, true, null) catch |err| {
            buffer.autosave_failed = true;
            if (recovery.samePath(buffer.path, app.selected orelse "")) saveError(space, err);
        };
        app.window.waker().wake();
    }
}

/// Save As writes a new file without clearing or overwriting the source draft.
pub fn saveCopy(app: *Workbench, destination: []const u8) !void {
    var span = logging.start(app.log, &app.io, "app.editor.save_copy_started");
    const guard = span.context().trace.associatePanic();
    defer guard.restore();
    const result = writeCopy(app, destination);
    span.finish("app.editor.save_copy_finished", if (result) |_| .success else |err| logging.failure(err, .storage), .{});
    return result;
}

fn writeCopy(app: *Workbench, destination: []const u8) !void {
    if (!trust.validateExecutionRoot(app)) return error.RestrictedWorkspace;
    const root = std.mem.trimEnd(u8, app.workspace_path orelse return error.InvalidPath, "/\\");
    const source = app.selected orelse return error.InvalidPath;
    if (protected(app, source)) return error.InvalidPath;
    const index = app.editor.find(source) orelse return error.InvalidPath;
    const path = std.Io.Dir.path;
    if (destination.len <= root.len + 1 or !path.isSep(destination[root.len]) or
        !std.os.windows.eqlIgnoreCaseWtf8(root, destination[0..root.len])) return error.InvalidPath;
    const relative = try app.allocator.dupe(u8, destination[root.len + 1 ..]);
    defer app.allocator.free(relative);
    for (relative) |*ch| if (ch.* == '\\') {
        ch.* = '/';
    };
    const buffer = &app.editor.buffers.items[index];
    const lang = if (app.config.matchLanguage(source)) |entry| entry.definition.name else null;
    const bytes = try save_format.encode(app.allocator, buffer.value.text(), buffer.bom, buffer.crlf, buffer.existing_eol, &app.config.editor, lang);
    defer app.allocator.free(bytes);
    try files.saveCopy(app.io, app.workspace_path.?, relative, bytes);
    app.openPreview(relative, null);
}
