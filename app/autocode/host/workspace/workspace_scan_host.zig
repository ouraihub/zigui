//! Host-side ownership of project snapshot requests and accepted results.
const Workbench = @import("../../workbench.zig").Workbench;
const shell = @import("autocode_shell");
const project = @import("autocode_project");
const E = @import("autocode_settings_contract").editor;

pub fn start(app: *Workbench, worker: *project.Worker, path: []const u8) !void {
    var scan = project.ScanOperation.start(app.log, &app.io, .initial);
    const guard = scan.span.trace.associatePanic();
    defer guard.restore();
    worker.start(app.allocator, app.io, path, app.window.waker(), policy(app), scan, app.editor.startup_loading) catch |err| {
        scan.fail(.submit, err);
        return err;
    };
}

pub fn configure(app: *Workbench, worker: *project.Worker) void {
    var scan = project.ScanOperation.start(app.log, &app.io, .configure);
    const guard = scan.span.trace.associatePanic();
    defer guard.restore();
    worker.configure(policy(app), scan) catch |err| {
        scan.fail(.submit, err);
        worker.cancelFinder(.superseded);
    };
    app.finder_requested = false;
    clearFinder(app);
}

fn policy(app: *const Workbench) project.ScanPolicy {
    const prefs = &app.config.editor;
    return .{
        .exclusions = prefs.get(.file_scan_exclusions, null).?.names,
        .inclusions = prefs.get(.file_scan_inclusions, null).?.names,
        .protected = if (app.config.general.redact_private_values) app.config.general.private_files else null,
        .depth = @intFromFloat(@min(prefs.number(.file_scan_depth, null), 256)),
        .symlinks = if (prefs.choice(E.search_files.ScanSymlinks, .scan_symlinks, null) == .always) .always else .expanded,
        .git_enabled = !prefs.flag(.git_disable_git, null),
        .git_diff = prefs.flag(.git_enable_diff, null),
        .git_status = prefs.flag(.git_enable_status, null),
        .git_default_branch = prefs.choice(enum { head, default_branch }, .git_diff_base, null) == .default_branch,
    };
}

pub fn clearFinder(app: *Workbench) void {
    app.shell.workspace.finder_entries = null;
    if (app.finder_snapshot) |*snapshot| snapshot.deinit();
    app.finder_snapshot = null;
}

fn wantsFinder(app: *const Workbench) bool {
    return app.shell.navigation.open and app.shell.navigation.mode == .files and shell.finderIncludesIgnored(&app.shell.workspace);
}

pub fn receive(app: *Workbench, result: *?project.ScanResult) void {
    var scan = result.* orelse return;
    result.* = null;
    if (!app.finder_requested or !wantsFinder(app)) {
        scan.discard(.canceled);
        return;
    }
    const guard = scan.operation.span.trace.associatePanic();
    defer guard.restore();
    const snapshot = scan.accept() catch return;
    clearFinder(app);
    app.finder_snapshot = snapshot;
    app.shell.workspace.finder_entries = app.finder_snapshot.?.items();
}

pub fn receiveTree(app: *Workbench, result: *?project.ScanResult) void {
    var scan = result.* orelse return;
    result.* = null;
    const guard = scan.operation.span.trace.associatePanic();
    defer guard.restore();
    const snapshot = scan.accept() catch |err| {
        if (err != error.Canceled) app.shell.workspace.status = .failed;
        return;
    };
    const reveal = !app.shell.workspace.canRevealSelection();
    if (app.snapshot) |*old| old.deinit();
    app.snapshot = snapshot;
    app.markdown_host.images.reset();
    app.shell.workspace.setEntries(app.snapshot.?.items());
    app.shell.workspace.status = .ready;
    if (reveal) _ = app.shell.workspace.autoRevealSelection(app.allocator);
}

pub fn handle(app: *Workbench) void {
    const worker = app.worker orelse return;
    if (app.shell.workspace.expand_request) |path| {
        app.shell.workspace.expand_request = null;
        var scan = project.ScanOperation.start(app.log, &app.io, .expand);
        const guard = scan.span.trace.associatePanic();
        defer guard.restore();
        worker.expand(path, scan) catch |err| scan.fail(.submit, err);
    }
    const requested = wantsFinder(app);
    if (requested == app.finder_requested) return;
    app.finder_requested = requested;
    if (requested) {
        var scan = project.ScanOperation.start(app.log, &app.io, .finder);
        const guard = scan.span.trace.associatePanic();
        defer guard.restore();
        worker.expandAll(scan) catch |err| scan.fail(.submit, err);
    } else {
        worker.cancelFinder(.canceled);
        clearFinder(app);
    }
}
