//! Workbench boundary for explicit local Git writes.
const project = @import("autocode_project");
const Workbench = @import("workbench.zig").Workbench;
const trust = @import("workspace_trust.zig");

pub fn handle(app: *Workbench) void {
    const state = &app.shell.git_actions;
    if (!trust.executionAllowed(app)) state.review = false;
    const request = state.request orelse return;
    state.request = null;
    const action: project.git_write.Action = switch (request) {
        .init => |branch| .{ .init = branch },
        .stage => |path| .{ .stage = path },
        .unstage => |path| .{ .unstage = path },
        .commit => |commit| .{ .commit = .{
            .title = commit.title,
            .name = commit.name,
            .email = commit.email,
            .index_digest = commit.index_digest,
            .head_oid = commit.head_oid,
            .head_digest = commit.head_digest,
            .reviewed_files = commit.reviewed_files,
        } },
    };
    defer app.window.waker().wake();
    if (perform(app, action)) |_| {
        state.notice = .done;
    } else |err| {
        state.notice = switch (err) {
            error.RestrictedWorkspace => .restricted,
            error.Conflict, error.IndexChanged, error.HeadChanged, error.WorkspaceChanged, error.UnreviewedChanges => .changed,
            error.Locked, error.PathAlreadyExists => .locked,
            error.PrivatePath => .private_path,
            error.Unsupported => .unsupported,
            else => .failed,
        };
        if (err != error.IndexChanged and err != error.HeadChanged) return;
    }
    // Discard pre-write scans; even without a watcher the new generation will refresh.
    if (app.shell.git_panel) |*old| old.deinit();
    app.shell.git_panel = null;
    app.shell.git_diff.open = false;
    if (app.worker) |worker| {
        app.git_panel_requested = true;
        worker.requestGitPanel(app.git_panel_generation.next());
    }
}

fn perform(app: *Workbench, action: project.git_write.Action) anyerror!void {
    if (!trust.validateExecutionRoot(app)) return error.RestrictedWorkspace;
    const root = trust.executionRoot(app) orelse return error.RestrictedWorkspace;
    if (action == .stage) if (app.editor.find(action.stage)) |index| {
        if (app.editor.buffers.items[index].dirty) return error.Conflict;
    };
    try project.git_write.run(app.allocator, app.io, root, app.workspace_trust.inode, app.config.general.private_files, action);
}
