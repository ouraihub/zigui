//! UI-thread owner of editable buffers. Preview worker updates never replace drafts.
const std = @import("std");
const builtin = @import("builtin");
const ui = @import("zigui_ui");
const settings = @import("autocode_settings_contract");
const Workbench = @import("workbench.zig").Workbench;
const Workspace = @import("autocode_shell").Workspace;
const files = @import("autocode_project").editor_file;
const recovery = @import("workspace_recovery.zig");
const trust = @import("workspace_trust.zig");
const Allocator = std.mem.Allocator;
const bom_bytes = "\xef\xbb\xbf";

const Buffer = struct {
    path: []u8,
    value: ui.EditBuffer,
    base: files.Digest,
    identity: ?files.Version,
    bom: bool,
    crlf: bool,
    normalized_base: ?files.Digest = null,
    published: bool = false,
    generation: usize,
    revision: u64,
    journaled: bool = false,
    dirty: bool = false,

    fn init(gpa: Allocator, data: recovery.Draft, identity: ?files.Version, generation: usize) !Buffer {
        var field = ui.EditBuffer.init(gpa);
        errdefer field.deinit();
        field.max_bytes = files.max_bytes - (if (data.bom) bom_bytes.len else @as(usize, 0));
        field.reject_nul = true;
        field.crlf_budget = data.crlf;
        try field.setText(data.text);
        return .{ .path = try gpa.dupe(u8, data.path), .value = field, .base = data.base, .identity = identity, .bom = data.bom, .crlf = data.crlf, .generation = generation, .revision = field.revision };
    }

    fn deinit(self: *Buffer, gpa: Allocator) void {
        self.value.deinit();
        gpa.free(self.path);
    }

    fn record(self: *const Buffer) recovery.Draft {
        return .{ .path = self.path, .text = self.value.text(), .base = self.base, .bom = self.bom, .crlf = self.crlf };
    }

    fn encode(self: *const Buffer, gpa: Allocator) ![]u8 {
        const text = self.value.text();
        const bytes = try gpa.alloc(u8, try encodedLength(text, self.bom, self.crlf));
        var pos: usize = 0;
        if (self.bom) {
            @memcpy(bytes[0..bom_bytes.len], bom_bytes);
            pos = bom_bytes.len;
        }
        if (!self.crlf) {
            @memcpy(bytes[pos..], text);
            return bytes;
        }
        for (text) |ch| {
            if (ch == '\n') {
                bytes[pos] = '\r';
                pos += 1;
            }
            bytes[pos] = ch;
            pos += 1;
        }
        return bytes;
    }
};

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

    pub fn deinit(self: *State, gpa: Allocator) void {
        for (self.buffers.items) |*buffer| buffer.deinit(gpa);
        self.buffers.deinit(gpa);
        if (self.last_workspace) |root| gpa.free(root);
        if (self.last_selected) |path| gpa.free(path);
    }

    fn find(self: *const State, path: []const u8) ?usize {
        for (self.buffers.items, 0..) |buffer, i| if (recovery.samePath(path, buffer.path)) return i;
        return null;
    }

    fn remove(self: *State, gpa: Allocator, i: usize) void {
        var old = self.buffers.orderedRemove(i);
        old.deinit(gpa);
    }

    fn nextGeneration(self: *State) usize {
        self.next_generation +%= 1;
        return self.next_generation;
    }
};

fn encodedLength(text: []const u8, bom: bool, crlf: bool) !usize {
    const len = text.len + (if (bom) bom_bytes.len else @as(usize, 0)) +
        (if (crlf) std.mem.count(u8, text, "\n") else @as(usize, 0));
    if (len > files.max_bytes) return error.TooLarge;
    return len;
}

/// Preserve BOM; uniform CRLF stays CRLF. Mixed and legacy CR line endings
/// normalize to LF on the first save. Untouched files are never rewritten.
fn normalize(gpa: Allocator, bytes: []const u8) !struct { text: []u8, bom: bool, crlf: bool } {
    const bom = std.mem.startsWith(u8, bytes, bom_bytes);
    const source = if (bom) bytes[bom_bytes.len..] else bytes;
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(gpa);
    try text.ensureTotalCapacityPrecise(gpa, source.len);
    var has_crlf = false;
    var has_other_eol = false;
    var i: usize = 0;
    while (i < source.len) : (i += 1) {
        const ch = source[i];
        switch (ch) {
            '\r' => {
                if (i + 1 < source.len and source[i + 1] == '\n') {
                    i += 1;
                    has_crlf = true;
                } else has_other_eol = true;
                text.appendAssumeCapacity('\n');
            },
            '\n' => {
                has_other_eol = true;
                text.appendAssumeCapacity(ch);
            },
            else => text.appendAssumeCapacity(ch),
        }
    }
    return .{ .text = try text.toOwnedSlice(gpa), .bom = bom, .crlf = has_crlf and !has_other_eol };
}

pub fn protected(app: *const Workbench, path: []const u8) bool {
    return app.config.general.redact_private_values and private(app.config.general, path);
}

fn private(general: settings.General, path: []const u8) bool {
    // Fail closed for unsupported names, paths with alternate separators, and
    // Windows short-name aliases. These are never persisted as drafts either.
    if (!files.validRelative(path) or (builtin.os.tag == .windows and std.mem.indexOfScalar(u8, path, '~') != null)) return true;
    for (general.private_files) |pattern| if (matches(pattern, path)) return true;
    return false;
}

fn sep(ch: u8) bool {
    return ch == '/' or ch == '\\';
}

fn scalar(str: []const u8) usize {
    return @min(str.len, std.unicode.utf8ByteSequenceLength(str[0]) catch 1);
}

/// `*`/`?` match within a component, and `**` as a component crosses
/// directories (including zero). A bare name pattern also matches a basename.
/// Matching is case-insensitive on Windows, including UTF-8 path names.
fn matches(pattern: []const u8, path: []const u8) bool {
    if (pattern.len == 0 or !std.unicode.utf8ValidateSlice(pattern)) return false;
    if (std.mem.indexOfAny(u8, pattern, "/\\") == null) {
        const name = if (std.mem.lastIndexOfScalar(u8, path, '/')) |i| path[i + 1 ..] else path;
        return matchComponent(pattern, name);
    }
    // Each later globstar supersedes the preceding one for retry: it can
    // absorb any remaining components without revisiting earlier matches.
    var p: usize = 0;
    var s: usize = 0;
    var retry_pattern: ?usize = null;
    var retry_path: usize = 0;
    while (true) {
        if (p == pattern.len and s == path.len) return true;
        if (p < pattern.len) {
            var end = p;
            while (end < pattern.len and !sep(pattern[end])) : (end += 1) {}
            const next_p = @min(end + 1, pattern.len);
            if (std.mem.eql(u8, pattern[p..end], "**")) {
                if (next_p == pattern.len) return true;
                retry_pattern = next_p;
                retry_path = s;
                p = next_p;
                continue;
            }
            if (s < path.len) {
                const stop = std.mem.indexOfScalarPos(u8, path, s, '/') orelse path.len;
                if (matchComponent(pattern[p..end], path[s..stop])) {
                    p = next_p;
                    s = @min(stop + 1, path.len);
                    continue;
                }
            }
        }
        p = retry_pattern orelse return false;
        if (retry_path == path.len) return false;
        const stop = std.mem.indexOfScalarPos(u8, path, retry_path, '/') orelse path.len;
        retry_path = @min(stop + 1, path.len);
        s = retry_path;
    }
}

fn matchComponent(pattern: []const u8, name: []const u8) bool {
    var p: usize = 0;
    var s: usize = 0;
    var retry_pattern: ?usize = null;
    var retry_name: usize = 0;
    while (s < name.len) {
        if (p < pattern.len) switch (pattern[p]) {
            '*' => {
                p += 1;
                retry_pattern = p;
                retry_name = s;
                continue;
            },
            else => {
                const p_len = scalar(pattern[p..]);
                const s_len = scalar(name[s..]);
                if (pattern[p] == '?' or recovery.samePath(pattern[p..][0..p_len], name[s..][0..s_len])) {
                    p += p_len;
                    s += s_len;
                    continue;
                }
            },
        };
        p = retry_pattern orelse return false;
        retry_name += scalar(name[retry_name..]);
        s = retry_name;
    }
    while (p < pattern.len and pattern[p] == '*') : (p += 1) {}
    return p == pattern.len;
}

fn report(app: *Workbench, notice: @import("autocode_i18n").Message) void {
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
        space.edit_enabled = false;
        space.edit_private = false;
        return;
    };
    space.masked = protected(app, path);
    space.edit_private = private(app.config.general, path);
    space.edit_enabled = trust.executionAllowed(app) and files.validRelative(path) and app.workspace_path != null;
    space.edit_read_only = !trust.executionAllowed(app);
    if (state.find(path)) |i| {
        const buffer = &state.buffers.items[i];
        space.edit = &buffer.value;
        space.edit_memory_only = buffer.dirty and !buffer.journaled;
        space.edit_dirty = buffer.dirty;
        space.edit_generation = buffer.generation;
    } else {
        space.edit = null;
        space.edit_memory_only = false;
        space.edit_dirty = false;
    }
}

pub fn beforeFrame(app: *Workbench) void {
    const picker = &app.shell.navigation;
    if (picker.search == .result) for (picker.search.result.hits) |hit| {
        if (!protected(app, hit.path)) continue;
        picker.picked_hit = null;
        picker.clearSearch(); // Config changed after those results were accepted.
        break;
    };
    projectView(app);
}

pub fn afterFrame(app: *Workbench) void {
    const state = &app.editor;
    if (!app.config.general.restore_unsaved_buffers) state.recovery_attempted = false;
    if (app.workspace_path != null and app.config_dir != null and !state.recovery_attempted) {
        loadDrafts(app) catch report(app, .draft_recovery_failed);
    }
    if (state.recovery_attempted and !state.recovery_loaded and app.shell.path_notice == null)
        report(app, .draft_recovery_failed);
    collectChanges(app);
    const space = &app.shell.workspace;
    if (space.edit_action) |action| {
        space.edit_action = null;
        perform(app, action) catch |err| {
            space.edit_note = switch (err) {
                error.Conflict, error.NotRegularFile, error.NotDirectory, error.NotDir, error.SymLinkLoop, error.FileNotFound => .conflict,
                error.TooLarge, error.InvalidUtf8 => .invalid_edit,
                error.RestrictedWorkspace => .restricted,
                error.TooManyDrafts => .limit,
                else => .failed,
            };
        };
        app.window.waker().wake();
    }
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
    if (flush(app)) |_| {
        if (state.recovery_loaded and app.shell.path_notice == .draft_recovery_failed) app.shell.path_notice = null;
    } else |_| report(app, .draft_recovery_failed);
    projectView(app);
    remember(app);
}

fn collectChanges(app: *Workbench) void {
    for (app.editor.buffers.items) |*buffer| {
        if (buffer.revision == buffer.value.revision) continue;
        buffer.revision = buffer.value.revision;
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
        .begin => {
            if (protected(app, path) or space.preview != .lines or state.find(path) != null) return error.InvalidPath;
            if (state.buffers.items.len == recovery.max_drafts) return error.TooManyDrafts;
            const bytes = app.bytes orelse return error.InvalidPath;
            const disk = try files.read(app.allocator, app.io, root, path);
            defer app.allocator.free(disk.bytes);
            if (!std.mem.eql(u8, bytes, disk.bytes)) return error.Conflict;
            const text = try normalize(app.allocator, bytes);
            defer app.allocator.free(text.text);
            var buffer = try Buffer.init(app.allocator, .{ .path = path, .text = text.text, .base = disk.version.hash, .bom = text.bom, .crlf = text.crlf }, disk.version, state.nextGeneration());
            errdefer buffer.deinit(app.allocator);
            buffer.normalized_base = files.digest(text.text);
            try state.buffers.append(app.allocator, buffer);
            space.edit_focus = true;
            space.edit_note = null;
            space.clearNavigation();
        },
        .save => {
            const i = state.find(path) orelse return;
            const buffer = &state.buffers.items[i];
            if (!buffer.dirty) return;
            const bytes = try buffer.encode(app.allocator);
            defer app.allocator.free(bytes);
            try files.save(app.allocator, app.io, root, path, buffer.base, buffer.identity, bytes);
            const published = buffer.published;
            state.remove(app.allocator, i);
            state.journal_dirty = state.journal_dirty or published;
            space.edit_note = .saved;
            // Invalidate old preview data immediately; watcher or reselect refreshes it.
            app.clearPreview();
            space.preview = .loading;
            app.worker.?.select(path, app.generation.next()) catch {
                space.preview = .failed;
            };
        },
        .discard => {
            const i = state.find(path) orelse return;
            const slot = &state.buffers.items[i];
            // Don't resurrect an explicitly discarded draft after failed cleanup.
            if (slot.published) try persist(app, i);
            space.edit_note = if (slot.dirty) .discarded else null;
            state.remove(app.allocator, i);
            if (app.shell.path_notice == .drafts_blocked) app.shell.path_notice = null;
        },
    }
    space.confirm_discard = false;
}

/// Save As writes a new file without clearing or overwriting the source draft.
pub fn saveCopy(app: *Workbench, destination: []const u8) !void {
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
    const bytes = try app.editor.buffers.items[index].encode(app.allocator);
    defer app.allocator.free(bytes);
    try files.saveCopy(app.io, app.workspace_path.?, relative, bytes);
    app.openPreview(relative, null);
}

pub fn selected(app: *Workbench) void {
    const state = &app.editor;
    const space = &app.shell.workspace;
    var i: usize = state.buffers.items.len;
    while (i != 0) {
        i -= 1;
        const buffer = &state.buffers.items[i];
        if (!buffer.dirty and !recovery.samePath(buffer.path, app.selected orelse "")) state.remove(app.allocator, i);
    }
    space.confirm_discard = false;
    space.edit_focus = false;
    space.edit_note = null;
    projectView(app);
    remember(app);
}

fn loadDrafts(app: *Workbench) !void {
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
            if (disk) |snapshot| {
                defer app.allocator.free(snapshot.bytes);
                const format = try normalize(app.allocator, snapshot.bytes);
                defer app.allocator.free(format.text);
                if (format.bom == data.bom and format.crlf == data.crlf and std.mem.eql(u8, format.text, data.text)) {
                    prune = true;
                    continue;
                }
            }
            if (state.find(data.path) != null or state.buffers.items.len + candidates.items.len == recovery.max_drafts)
                return error.RecoveryMergeConflict;
            var candidate = try Buffer.init(app.allocator, data, null, state.nextGeneration());
            if (disk) |snapshot| if (std.mem.eql(u8, &snapshot.version.hash, &data.base)) {
                candidate.identity = snapshot.version;
            };
            errdefer candidate.deinit(app.allocator);
            candidate.dirty = true;
            candidate.published = true;
            candidate.journaled = !is_private;
            try candidates.append(app.allocator, candidate);
        }
        try state.buffers.appendSlice(app.allocator, candidates.items);
        if (candidates.items.len != 0) app.shell.workspace.edit_note = .recovered;
        candidates.clearRetainingCapacity();
        state.journal_dirty = state.journal_dirty or prune;
    }
    state.recovery_loaded = true;
}

fn flush(app: *Workbench) !void {
    const state = &app.editor;
    if (!state.recovery_loaded) return;
    const enabled = app.config.general.restore_unsaved_buffers;
    for (state.buffers.items) |*buffer| {
        const allowed = enabled and !private(app.config.general, buffer.path);
        if ((buffer.published and (!allowed or !buffer.dirty)) or (buffer.dirty and allowed and !buffer.journaled)) state.journal_dirty = true;
    }
    if (state.journal_dirty) try persist(app, null);
}

fn persist(app: *Workbench, omit: ?usize) !void {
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

/// A recoverable draft can be left behind; private, memory-only or failed
/// drafts must be saved or explicitly discarded first.
pub fn canLeave(app: *Workbench) bool {
    collectChanges(app);
    const persisted = if (flush(app)) |_| true else |_| false;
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
    remember(app);
    return true;
}

/// Called after Worker/root installation. Previous drafts were flushed by canLeave.
pub fn opened(app: *Workbench) void {
    resetProject(app);
    if (app.config_dir != null) loadDrafts(app) catch report(app, .draft_recovery_failed);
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
    remember(app);
}

/// Explicit Close Project, not app teardown: retains last_workspace and clears session_root.
pub fn closed(app: *Workbench) void {
    resetProject(app);
    app.editor.startup_dirty = true;
    remember(app);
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
}

/// Workbench teardown leaves the session metadata intact but releases the lease.
pub fn release(app: *Workbench) void {
    resetProject(app);
}

fn remember(app: *Workbench) void {
    const state = &app.editor;
    if (!state.write_startup or state.startup_loading) return;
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
            if (data.pane == .conversation and app.shell.conversation != null) app.shell.active_tab = .chat;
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

test "private globs match zero or more directories and Unicode scalars" {
    const t = std.testing;
    try t.expect(matches("**/.env*", ".env"));
    try t.expect(matches("**/*.pem", "one/two/key.pem"));
    try t.expect(matches("secrets\\**\\?.txt", "secrets/a/😀.txt"));
    try t.expect(matches("*.pem", "one/two/key.pem"));
    try t.expect(!matches("one/*.pem", "one/two/key.pem"));
    try t.expect(!matches("**/public/*.txt", "one/private/info.txt"));
    try t.expect(private(.{}, "dir/secrets.yml"));
    try t.expect(!private(.{}, "dir/public.txt"));
}

test "editor validates bytes and preserves BOM and uniform CRLF" {
    const t = std.testing;
    const gpa = t.allocator;
    const original = bom_bytes ++ "x\r\ny\r\n";
    const text = try normalize(gpa, original);
    defer gpa.free(text.text);
    var buf = try Buffer.init(gpa, .{ .path = "x.txt", .text = text.text, .base = files.digest(original), .bom = text.bom, .crlf = text.crlf }, null, 1);
    defer buf.deinit(gpa);
    try t.expectError(error.InvalidUtf8, buf.value.setText("x\x00"));
    try buf.value.replace(.{ .start = 0, .end = 1 }, "😀", .{ .start = 0, .end = 1 });
    try t.expectError(error.InvalidRange, buf.value.replace(.{ .start = 1, .end = 2 }, "a", .{ .start = 0, .end = 0 }));
    const saved = try buf.encode(gpa);
    defer gpa.free(saved);
    try t.expectEqualStrings(bom_bytes ++ "😀\r\ny\r\n", saved);
    const oversized: [files.max_bytes]u8 = @splat('\n');
    try t.expectError(error.TooLarge, encodedLength(&oversized, true, true));
    const mixed = try normalize(gpa, "x\r\ny\nold\r");
    defer gpa.free(mixed.text);
    try t.expect(!mixed.crlf);
    try t.expectEqualStrings("x\ny\nold\n", mixed.text);
}

test {
    _ = recovery;
}

test "workspace drafts survive switching and crash recovery; private drafts veto close" {
    const t = std.testing;
    const gpa = t.allocator;
    const io = t.io;
    const Config = @import("autocode_settings").Config;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "project");
    try tmp.dir.createDirPath(io, "config");
    const dir = try tmp.dir.openDir(io, "project", .{});
    defer dir.close(io);
    const config = try tmp.dir.openDir(io, "config", .{});
    defer config.close(io);
    try dir.writeFile(io, .{ .sub_path = "first.txt", .data = "initial\n" });
    try dir.writeFile(io, .{ .sub_path = ".env", .data = "initial secret\n" });
    var root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try dir.realPath(io, &root_buf)];
    var cfg = try Config.load(gpa, io, null);
    defer cfg.deinit();
    cfg.general.trust_all_worktrees = true;
    var text = try ui.FakeText.init(gpa);
    defer text.deinit();
    var window: ui.platform.Window = undefined;
    var app: Workbench = .{ .allocator = gpa, .config = &cfg, .config_dir = config, .window = &window, .io = io, .log = .disabled };
    try window.init(gpa, text.system(), ui.View.init(&app.shell, @TypeOf(app.shell).view), .{ .visible = false, .gpu = null });
    defer window.deinit();
    defer app.deinit();
    app.open(root);
    app.openPreview("first.txt", null);
    try waitForPreview(&app);
    try perform(&app, .begin);
    try app.editor.buffers.items[0].value.setText("unsaved 😀\n");
    afterFrame(&app);
    try t.expect(app.editor.buffers.items[0].journaled);
    app.openPreview(".env", null);
    try waitForPreview(&app);
    try perform(&app, .begin);
    try app.editor.buffers.items[1].value.setText("private draft value\n");
    afterFrame(&app);
    cfg.general.redact_private_values = true;
    beforeFrame(&app);
    try t.expect(app.shell.workspace.masked);
    try t.expect(!canLeave(&app));
    const lease = app.editor.lease.?;
    const journal = (try lease.read(gpa, io, config)).?;
    defer journal.deinit();
    try t.expectEqual(@as(usize, 1), journal.value.drafts.len);
    try t.expectEqualStrings("first.txt", journal.value.drafts[0].path);
    try perform(&app, .discard);
    try t.expect(canLeave(&app));

    // Simulate process exit after an external change, without saving the public draft.
    @import("workspace_locations.zig").close(&app);
    release(&app);
    try dir.writeFile(io, .{ .sub_path = "first.txt", .data = "external change" });
    app.open(root);
    app.openPreview("first.txt", null);
    try waitForPreview(&app);
    try t.expectEqualStrings("unsaved 😀\n", app.editor.buffers.items[0].value.text());
    try t.expectError(error.Conflict, perform(&app, .save));
    try t.expect(app.editor.buffers.items[0].dirty);
    try perform(&app, .discard);
    cfg.general.restore_unsaved_buffers = false;
    try perform(&app, .begin);
    try app.editor.buffers.items[0].value.setText("memory-only draft");
    afterFrame(&app);
    try t.expect(!canLeave(&app));
    try perform(&app, .save);
    try t.expect(canLeave(&app));
    const disk = try files.read(gpa, io, root, "first.txt");
    defer gpa.free(disk.bytes);
    try t.expectEqualStrings("memory-only draft", disk.bytes);
    try t.expect((try app.editor.lease.?.read(gpa, io, config)) == null);
}

fn waitForPreview(app: *Workbench) !void {
    const io = app.io;
    const deadline = std.Io.Timestamp.now(io, .awake).addDuration(.fromSeconds(3));
    while (true) {
        Workbench.beforeFrame(app);
        switch (app.shell.workspace.preview) {
            .lines => return,
            .loading => {},
            else => return error.PreviewFailed,
        }
        if (std.Io.Timestamp.now(io, .awake).nanoseconds >= deadline.nanoseconds) return error.PreviewTimedOut;
        try io.sleep(.fromMilliseconds(5), .awake);
    }
}
