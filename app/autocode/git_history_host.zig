//! UI-thread subscription to bounded local Git history and blame snapshots.
const std = @import("std");
const Generation = @import("zigui_base").Generation;
const Workbench = @import("workbench.zig").Workbench;
const Worker = @import("autocode_project").Worker;
const Update = @FieldType(Worker, "pending");

pub const State = struct {
    generation: Generation = .{},
    request: ?struct { graph: bool, blame: bool, selection: u64 } = null,
    files_generation: Generation = .{},
    /// The commit whose changed files are in flight.
    files_request: ?[20]u8 = null,
    avatars: @import("git_avatar_host.zig").State = .{},

    pub fn invalidate(self: *State, app: *Workbench) void {
        if (self.request != null) if (app.worker) |worker| worker.history.request(worker, null);
        self.request = null;
        _ = self.generation.next();
        clearGraph(app);
        app.shell.workspace.clearBlame();
        self.cancelFiles(app);
        // Keep the expansion and open file; both resolve again when the new snapshot arrives.
        const list = &app.shell.git_history_list;
        if (list.files) |*old| old.deinit();
        list.files = null;
    }

    fn cancelFiles(self: *State, app: *Workbench) void {
        if (self.files_request != null) if (app.worker) |worker| worker.commit_files.request(worker, null);
        self.files_request = null;
        _ = self.files_generation.next();
    }

    pub fn reset(self: *State, app: *Workbench) void {
        self.invalidate(app);
        self.avatars.reset(app);
        app.shell.git_history_list = .{};
        app.shell.git_history.open = false;
        app.shell.git_dock = .{};
        @import("title_worktree_host.zig").resetPicker(app);
    }

    pub fn refresh(self: *State, app: *Workbench) void {
        const worker = app.worker orelse return;
        const prefs = &app.config.editor;
        const space = &app.shell.workspace;
        const view = &app.shell.git_history;
        const allowed = @import("workspace_trust.zig").executionRoot(app) != null and !prefs.flag(.git_disable_git, null);
        const graph = allowed and ((view.open and view.view != .blame) or app.shell.panelSelected(.git));
        const blame = allowed and app.shell.active_tab == .workspace and space.preview == .lines and
            space.edit != null and !space.edit_dirty and !space.masked and !space.edit_private and !space.linked_preview and !space.edit_read_only and
            (prefs.flag(.git_inline_blame_enabled, null) or (view.open and view.view == .blame));
        const selection = if (blame) app.generation.value else 0;
        const next = if (graph or blame) @as(@TypeOf(self.request), .{ .graph = graph, .blame = blame, .selection = selection }) else null;
        if (std.meta.eql(next, self.request)) return;
        self.request = next;
        const generation = self.generation.next();
        if (!graph) clearGraph(app);
        if (!blame) app.shell.workspace.clearBlame();
        worker.history.request(worker, if (next != null) .{ .generation = generation, .graph = graph, .blame = blame } else null);
    }

    /// Loads the expanded commit's files once; collapsing cancels the read.
    pub fn refreshFiles(self: *State, app: *Workbench) void {
        const worker = app.worker orelse return;
        const wanted = if (@import("workspace_trust.zig").executionRoot(app) != null and !app.config.editor.flag(.git_disable_git, null))
            app.shell.git_history_list.wanted()
        else
            null;
        if (std.meta.eql(wanted, self.files_request)) return;
        self.cancelFiles(app);
        const commit = wanted orelse return;
        self.files_request = commit;
        worker.commit_files.request(worker, .{ .generation = self.files_generation.value, .commit = commit });
    }

    pub fn receiveFiles(self: *State, app: *Workbench, update: *@FieldType(Update, "commit_files")) void {
        const result = if (update.*) |*value| value else return;
        if (!self.files_generation.isCurrent(result.generation) or self.files_request == null) return;
        self.files_request = null;
        const list = &app.shell.git_history_list;
        if (list.files) |*old| old.deinit();
        list.files = result.files;
        update.* = null;
    }

    pub fn receive(self: *State, app: *Workbench, update: *@FieldType(Update, "history")) void {
        const result = if (update.*) |*value| value else return;
        const request = self.request orelse return;
        if (!self.generation.isCurrent(result.generation)) return;
        if (request.graph) {
            const view = &app.shell.git_remote;
            const next = if (result.graph) |*graph| if (graph.remote_plan) |*plan| plan else null else null;
            if (view.plan == null or next == null or !view.plan.?.sameTargets(next.?)) {
                view.review = null;
                view.menu_open = false;
            }
            if (app.shell.git_history_data) |*old| old.deinit();
            app.shell.git_history_data = result.graph;
            result.graph = null;
            const data = if (app.shell.git_history_data) |*graph| graph else null;
            view.plan = if (data) |graph| if (graph.remote_plan) |*plan| plan else null else null;
            view.branches = if (data) |graph| graph.branches else &.{};
        }
        if (request.blame and app.generation.isCurrent(request.selection)) {
            const space = &app.shell.workspace;
            if (space.git_blame) |*old| old.deinit();
            space.git_blame = result.blame;
            result.blame = null;
        }
    }
};

fn clearGraph(app: *Workbench) void {
    const view = &app.shell.git_remote;
    view.plan = null;
    view.branches = &.{};
    view.review = null;
    view.menu_open = false;
    view.request = null;
    if (app.shell.git_history_data) |*old| old.deinit();
    app.shell.git_history_data = null;
}
