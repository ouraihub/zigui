//! UI-thread subscription to bounded local Git history and blame snapshots.
const std = @import("std");
const Generation = @import("zigui_base").Generation;
const Workbench = @import("workbench.zig").Workbench;
const Worker = @import("autocode_project").Worker;
const Update = @FieldType(Worker, "pending");

pub const State = struct {
    generation: Generation = .{},
    request: ?struct { graph: bool, blame: bool, selection: u64 } = null,

    pub fn invalidate(self: *State, app: *Workbench) void {
        if (self.request != null) if (app.worker) |worker| worker.history.request(worker, null);
        self.request = null;
        _ = self.generation.next();
        clearGraph(app);
        app.shell.workspace.clearBlame();
    }

    pub fn reset(self: *State, app: *Workbench) void {
        self.invalidate(app);
        app.shell.git_history.open = false;
        app.shell.git_dock = .{};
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

    pub fn receive(self: *State, app: *Workbench, update: *@FieldType(Update, "history")) void {
        const result = if (update.*) |*value| value else return;
        const request = self.request orelse return;
        if (!self.generation.isCurrent(result.generation)) return;
        if (request.graph) {
            clearGraph(app);
            app.shell.git_history_data = result.graph;
            result.graph = null;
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
    if (app.shell.git_history_data) |*old| old.deinit();
    app.shell.git_history_data = null;
}
