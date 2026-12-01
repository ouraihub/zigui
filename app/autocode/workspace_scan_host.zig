//! Host-side ownership of the separate file finder scan and tree expansion requests.
const Workbench = @import("workbench.zig").Workbench;
const shell = @import("autocode_shell");
const project = @import("autocode_project");
const E = @import("autocode_settings_contract").editor;

pub fn configure(app: *Workbench, worker: *project.Worker) void {
    const prefs = &app.config.editor;
    worker.configure(.{
        .exclusions = prefs.get(.file_scan_exclusions, null).?.names,
        .inclusions = prefs.get(.file_scan_inclusions, null).?.names,
        .protected = if (app.config.general.redact_private_values) app.config.general.private_files else null,
        .depth = @intFromFloat(@min(prefs.number(.file_scan_depth, null), 256)),
        .symlinks = if (prefs.choice(E.search_files.ScanSymlinks, .scan_symlinks, null) == .always) .always else .expanded,
        .git_enabled = !prefs.flag(.git_disable_git, null),
        .git_diff = prefs.flag(.git_enable_diff, null),
        .git_status = prefs.flag(.git_enable_status, null),
        .git_default_branch = prefs.choice(enum { head, default_branch }, .git_diff_base, null) == .default_branch,
    }) catch app.log.warn("app.workspace.scan_settings_failed", .{});
    app.finder_requested = false;
    clearFinder(app);
}

pub fn clearFinder(app: *Workbench) void {
    app.shell.workspace.finder_entries = null;
    if (app.finder_snapshot) |*snapshot| snapshot.deinit();
    app.finder_snapshot = null;
}

fn wantsFinder(app: *const Workbench) bool {
    return app.shell.navigation.open and app.shell.navigation.mode == .files and shell.finderIncludesIgnored(&app.shell.workspace);
}

pub fn receive(app: *Workbench, result: *?project.Error!project.Snapshot) void {
    if (!app.finder_requested or !wantsFinder(app)) return;
    if (result.*) |value| {
        if (value) |snapshot| {
            clearFinder(app);
            app.finder_snapshot = snapshot;
            app.shell.workspace.finder_entries = app.finder_snapshot.?.items();
            result.* = null;
        } else |_| app.log.warn("app.workspace.finder_scan_failed", .{});
    }
}

pub fn handle(app: *Workbench) void {
    const worker = app.worker orelse return;
    if (app.shell.workspace.expand_request) |path| {
        app.shell.workspace.expand_request = null;
        worker.expand(path) catch app.log.warn("app.workspace.expand_failed", .{});
    }
    const requested = wantsFinder(app);
    if (requested == app.finder_requested) return;
    app.finder_requested = requested;
    if (requested) worker.expandAll() else clearFinder(app);
}
