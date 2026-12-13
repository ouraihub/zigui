//! Workbench boundary for explicit local Git writes.
const project = @import("autocode_project");
const Workbench = @import("../../workbench.zig").Workbench;
const trust = @import("../workspace/workspace_trust.zig");

const recovery = @import("../editor/workspace_recovery.zig");

pub fn handle(app: *Workbench) void {
    const state = &app.shell.git_actions;
    if (!trust.executionAllowed(app)) state.review = false;
    const request = state.request orelse return;
    state.request = null;
    const prefs = &app.config.editor;
    if (prefs.flag(.git_disable_git, null) or !prefs.flag(.git_enable_status, null)) return;
    if (request != .init and prefs.choice(@import("autocode_settings_contract").editor.version_control.DiffBase, .git_diff_base, null) != .head) return;
    if (request == .hunk and (!prefs.flag(.git_enable_diff, null) or !prefs.flag(.git_show_stage_restore_buttons, null))) return;
    const result = switch (request) {
        .init => |branch| perform(app, .{ .init = branch }),
        .stage => |path| perform(app, .{ .stage = path }),
        .unstage => |path| perform(app, .{ .unstage = path }),
        .stage_all, .unstage_all => performBatch(app, request == .stage_all),
        .hunk => |hunk| perform(app, .{ .hunk = .{
            .path = hunk.path,
            .kind = switch (hunk.kind) {
                .stage => .stage,
                .unstage => .unstage,
                .restore => .restore,
            },
            .old_range = .{ .start = hunk.span.old_range.start, .end = hunk.span.old_range.end },
            .new_range = .{ .start = hunk.span.new_range.start, .end = hunk.span.new_range.end },
            .before = hunk.diff.before,
            .after = hunk.diff.after,
            .work_exists = hunk.work_exists,
            .index_digest = hunk.index_digest,
            .head_oid = hunk.head_oid,
            .head_digest = hunk.head_digest,
        } }),
        .commit => |commit| perform(app, .{ .commit = .{
            .title = commit.title,
            .name = commit.name,
            .email = commit.email,
            .index_digest = commit.index_digest,
            .head_oid = commit.head_oid,
            .head_digest = commit.head_digest,
            .reviewed_files = commit.reviewed_files,
        } }),
    };
    defer app.window.waker().wake();
    if (result) |_| {
        state.notice = .done;
        if (request == .commit) {
            if (state.title) |*title| title.setText("") catch unreachable;
            app.git_history_request.invalidate(app);
        }
        if (request == .hunk and request.hunk.kind == .restore) if (app.selected) |path| {
            if (recovery.samePath(path, request.hunk.path)) @import("../editor/workspace_editor.zig").refreshPreview(app, path);
        };
    } else |err| {
        state.notice = switch (err) {
            error.RestrictedWorkspace => .restricted,
            error.Conflict, error.IndexChanged, error.HeadChanged, error.WorkspaceChanged, error.UnreviewedChanges => .changed,
            error.Locked, error.PathAlreadyExists => .locked,
            error.PrivatePath => .private_path,
            error.Unsupported => .unsupported,
            else => .failed,
        };
        if (err != error.IndexChanged and err != error.HeadChanged and err != error.WorkspaceChanged) return;
    }
    // Discard pre-write scans; even without a watcher the new generation will refresh.
    if (app.shell.git_panel) |*old| old.deinit();
    app.shell.git_panel = null;
    if (request != .hunk) app.shell.git_diff.open = false;
    if (app.worker) |worker| {
        app.git_panel_requested = true;
        worker.requestGitPanel(app.git_panel_generation.next());
    }
}

// The host consumes the snapshot shown in this frame. No request borrows redraw scratch memory.
fn performBatch(app: *Workbench, stage: bool) anyerror!void {
    const result = if (app.shell.git_panel) |*value| value else return error.IndexChanged;
    if (result.* != .ready or result.ready.limited or result.ready.comparison != .head) return error.IndexChanged;
    const snapshot = &result.ready;
    const head_digest = snapshot.head_digest orelse return error.HeadChanged;
    var paths: [2048][]const u8 = undefined;
    var count: usize = 0;
    for (snapshot.changes) |change| {
        if (change.staged == .conflict) return error.Conflict;
        if ((if (stage) change.worktree else change.staged) == null) continue;
        if (count == paths.len) return error.TooLarge;
        paths[count] = change.path;
        count += 1;
    }
    const batch: @FieldType(project.git_write.Action, "stage_all") = .{
        .paths = paths[0..count],
        .index_digest = snapshot.index_digest,
        .head_oid = snapshot.head_oid,
        .head_digest = head_digest,
    };
    return perform(app, if (stage) .{ .stage_all = batch } else .{ .unstage_all = batch });
}

fn perform(app: *Workbench, action: project.git_write.Action) anyerror!void {
    if (!trust.validateExecutionRoot(app)) return error.RestrictedWorkspace;
    const root = trust.executionRoot(app) orelse return error.RestrictedWorkspace;
    switch (action) {
        .stage => |path| try checkDraft(app, path),
        .stage_all => |batch| for (batch.paths) |path| try checkDraft(app, path),
        .hunk => |hunk| if (hunk.kind != .unstage) try checkDraft(app, hunk.path),
        else => {},
    }
    try project.git_write.run(app.allocator, app.io, root, app.workspace_trust.inode, app.config.general.private_files, action);
}

fn checkDraft(app: *const Workbench, path: []const u8) !void {
    if (app.editor.find(path)) |index| {
        if (app.editor.buffers.items[index].dirty) return error.Conflict;
    }
}
