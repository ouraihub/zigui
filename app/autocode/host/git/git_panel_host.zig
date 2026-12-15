//! Owns UI-side Git status requests and accepts snapshots for the active generation.
const Generation = @import("zigui_base").Generation;
const Update = @import("autocode_project").WorkerUpdate;
const Workbench = @import("../../workbench.zig").Workbench;

pub const State = struct {
    generation: Generation = .{},
    requested: bool = false,

    pub fn refresh(self: *State, app: *Workbench, force: bool) void {
        if (app.worker == null) return;
        const prefs = &app.config.editor;
        const visible = !prefs.flag(.git_disable_git, null) and prefs.flag(.git_enable_status, null) and
            (app.shell.panelSelected(.git) or app.shell.git_diff.open or
                (app.shell.panelSelected(.outline) and prefs.flag(.outline_panel_git_status, null)));
        if (visible != self.requested or (visible and force)) self.subscribe(app, visible);
    }

    pub fn receive(self: *const State, app: *Workbench, update: *Update) void {
        const result = update.git_panel orelse return;
        if (!self.requested or !self.generation.isCurrent(update.git_panel_generation)) return;
        app.shell.git_diff.restore_review = null;
        discardSnapshot(app);
        app.shell.git_panel = result;
        update.git_panel = null;
    }

    /// Supersede scans that began before a write or before a stale review was detected.
    pub fn invalidateAfterWrite(self: *State, app: *Workbench, keep_diff: bool) void {
        discardSnapshot(app);
        if (!keep_diff) app.shell.git_diff.open = false;
        self.subscribe(app, true);
    }

    /// Clear the subscription and view data on configuration or workspace changes.
    pub fn reset(self: *State, app: *Workbench) void {
        self.subscribe(app, false);
        discardSnapshot(app);
        app.shell.git_diff.open = false;
        app.shell.git_actions.reset();
    }

    fn subscribe(self: *State, app: *Workbench, enabled: bool) void {
        const generation = self.generation.next();
        self.requested = enabled and app.worker != null;
        if (app.worker) |worker| {
            if (self.requested) worker.requestGitPanel(generation) else worker.cancelGitPanel();
        }
    }
};

fn discardSnapshot(app: *Workbench) void {
    if (app.shell.git_panel) |*old| old.deinit();
    app.shell.git_panel = null;
}
