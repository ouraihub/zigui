//! Path selection and UI-thread ownership of the active project.
const std = @import("std");
const base = @import("zigui_base");
const project = @import("autocode_project");
const Workbench = @import("../../workbench.zig").Workbench;
const Kind = @import("autocode_shell").Shell.OpenKind;
const routing = @import("../../platform/windows/window_routing.zig");
const trust = @import("workspace_trust.zig");
const editor = @import("../editor/workspace_editor.zig");
const path = std.Io.Dir.path;
const tree = @import("workspace_tree_host.zig");
const location_paths = @import("workspace_location_paths.zig");

const resolve = location_paths.resolve;
const absolutePath = location_paths.absolutePath;
const within = location_paths.within;

pub fn invalid(app: *Workbench) void {
    fail(app);
}

pub fn handle(app: *Workbench) bool {
    if (trust.takeLocation(app)) |choice| {
        if (choice.kind == .close_project) {
            closeRequested(app);
        } else apply(app, choice.kind, choice.path);
        return true;
    }
    if (tree.handle(app)) return true;
    if (app.shell.path_dialog_submit) {
        app.shell.path_dialog_submit = false;
        if (app.shell.path_dialog_open) if (app.shell.path_dialog_value) |*value| {
            const kind = app.shell.path_dialog_kind;
            const input = std.mem.trim(u8, value.text(), " \t\r\n");
            const picked = if (input.len >= 2 and input[0] == '"' and input[input.len - 1] == '"')
                input[1 .. input.len - 1]
            else
                input;
            const completed = switch (kind) {
                .create_file => if (tree.createFile(app, picked)) |_| true else |_| false,
                .save_as => saveCopy(app, picked),
                else => choose(app, kind, picked, true),
            };
            if (completed) {
                app.shell.path_dialog_open = false;
            } else app.shell.path_dialog_failed = true;
            app.window.waker().wake();
            return true;
        };
    }
    const picker = &app.shell.title_worktrees;
    if (picker.picked) |picked| {
        picker.picked = null;
        if (trust.executionRoot(app) != null and trust.validateExecutionRoot(app))
            _ = choose(app, .folder, picked, false);
        return true;
    }
    @import("../git/title_worktree_host.zig").loadPicker(app);
    if (app.shell.recent_request) |picked| {
        app.shell.recent_request = null;
        _ = choose(app, .folder, picked, true);
        return true;
    }
    if (app.shell.open_location) |kind| {
        app.shell.open_location = null;
        if (kind == .close_project) {
            trust.requestLocation(app, kind, null);
        } else if (!app.shell.general.use_system_path_prompts) {
            app.shell.showPathDialog(kind);
            app.window.waker().wake();
        } else {
            const title = app.shell.locale.text(if (kind == .save_as) .save_as else if (kind == .file) .open_file else .open_folder);
            const picked = app.window.pickPath(app.allocator, title, if (kind == .save_as) .save else if (kind == .file) .file else .folder) catch {
                if (kind == .save_as) app.shell.path_notice = .save_as_failed;
                fail(app);
                return true;
            };
            if (picked) |value| {
                defer app.allocator.free(value);
                if (!app.window.closed) {
                    _ = if (kind == .save_as) saveCopy(app, value) else choose(app, kind, value, true);
                }
            }
        }
        return true;
    }
    if (!app.shell.menu.open and !app.shell.settingsOpen() and !app.shell.center.split_menu) if (app.window_routing) |listener| {
        var storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
        if (listener.take(&storage)) |picked| {
            app.window.activate();
            _ = choose(app, null, picked, false);
            return true;
        }
    };
    return false;
}

fn saveCopy(app: *Workbench, path_value: []const u8) bool {
    @import("../editor/workspace_editor_save.zig").saveCopy(app, path_value) catch {
        app.shell.path_notice = .save_as_failed;
        app.window.waker().wake();
        return false;
    };
    app.shell.path_notice = null;
    app.window.waker().wake();
    return true;
}

fn choose(app: *Workbench, kind: ?Kind, picked: []const u8, use_preference: bool) bool {
    const target = resolve(app.allocator, app.io, kind, picked) catch {
        fail(app);
        return false;
    };
    defer target.deinit(app.allocator);
    app.shell.open_failed = false;
    app.shell.path_notice = null;
    if (use_preference and app.shell.general.default_open_behavior == .new_window) {
        const locale = if (app.shell.locale == .en) "en" else "zh-CN";
        routing.spawn(app.allocator, app.io, app.config_dir, locale, target.path) catch {
            fail(app);
            return false;
        };
    } else if (app.workspace_path) |current| {
        if ((target.kind == .file and within(current, target.path) != null) or
            (target.kind == .folder and std.mem.eql(u8, current, target.path)))
        {
            open(app, target.kind, target.path) catch {
                fail(app);
                return false;
            };
        } else trust.requestLocation(app, target.kind, target.path);
    } else trust.requestLocation(app, target.kind, target.path);
    app.window.waker().wake();
    return true;
}

/// Null is a canceled selection. Confirms the new root before releasing the old project.
pub fn apply(app: *Workbench, kind: Kind, picked: ?[]const u8) void {
    const logging = @import("../logging/operation_log.zig");
    var span = logging.start(app.log, &app.io, "app.workspace.open_started");
    const guard = span.context().trace.associatePanic();
    defer guard.restore();
    const result = applyLocation(app, kind, picked, &span);
    span.finish("app.workspace.open_finished", openOutcome(result), .{ .kind = kind });
    _ = result catch return fail(app);
}

fn applyLocation(app: *Workbench, kind: Kind, picked: ?[]const u8, span: *const base.log.Span) !bool {
    const location = picked orelse return false;
    if (!absolutePath(location)) return error.InvalidLocation;
    const target = try resolve(app.allocator, app.io, kind, location);
    defer target.deinit(app.allocator);
    return openResolved(app, target.kind, target.path, span);
}

fn open(app: *Workbench, kind: Kind, location: []const u8) !void {
    const logging = @import("../logging/operation_log.zig");
    var span = logging.start(app.log, &app.io, "app.workspace.open_started");
    const guard = span.context().trace.associatePanic();
    defer guard.restore();
    const result = openResolved(app, kind, location, &span);
    span.finish("app.workspace.open_finished", openOutcome(result), .{ .kind = kind });
    _ = try result;
}

fn openOutcome(result: anyerror!bool) base.log.Outcome {
    const opened = result catch |err| return @import("../logging/operation_log.zig").failure(err, .storage);
    return if (opened) .success else .{ .failure = .canceled };
}

fn openResolved(app: *Workbench, kind: Kind, location: []const u8, span: *const base.log.Span) !bool {
    // Callers have checked the type and canonicalized the path before changing anything.
    const root = switch (kind) {
        .folder => location,
        .file => path.dirname(location) orelse return error.InvalidLocation,
        .close_project, .save_as, .create_file => return error.InvalidLocation,
    };
    if (kind == .file) if (app.workspace_path) |current| {
        if (within(current, location)) |relative| {
            const selected = try app.allocator.dupe(u8, relative);
            defer app.allocator.free(selected);
            for (selected) |*byte| if (path.isSep(byte.*)) {
                byte.* = '/';
            };
            app.shell.open_failed = false;
            app.openPreview(selected, null);
            return true;
        }
    };
    if (kind == .folder) if (app.workspace_path) |current| {
        if (std.mem.eql(u8, current, location)) {
            app.shell.open_failed = false;
            app.shell.path_notice = null;
            app.shell.center.zoomed = false;
            app.shell.showProjectSidebar();
            app.window.waker().wake();
            return true;
        }
    };
    if (!editor.canLeave(app)) return false;
    const Timing = @import("../../startup/startup_timing.zig").Timing;
    const dir = dir: {
        const sample = Timing.measure(app.startup_timing, .root_check);
        defer sample.end();
        const opened = try std.Io.Dir.openDirAbsolute(app.io, root, .{ .follow_symlinks = false, .iterate = true });
        errdefer opened.close(app.io);
        if ((try opened.stat(app.io)).kind != .directory) return error.InvalidLocation;
        break :dir opened;
    };
    defer dir.close(app.io);
    const owned = try app.allocator.dupe(u8, root);
    errdefer app.allocator.free(owned);
    const worker = try app.allocator.create(project.Worker);
    errdefer app.allocator.destroy(worker);
    {
        const sample = Timing.measure(app.startup_timing, .worker_start);
        defer sample.end();
        try @import("workspace_scan_host.zig").start(app, worker, owned);
    }
    close(app);
    app.workspace_path = owned;
    app.worker = worker;
    app.startup_title_pending = app.editor.startup_loading;
    app.shell.project_name = path.basename(owned);
    app.shell.workspace.tree_root_name = app.shell.project_name;
    app.shell.absolute_root = owned;
    app.shell.workspace.status = .loading;
    app.shell.showStartupPanel();
    {
        const sample = Timing.measure(app.startup_timing, .trust_setup);
        defer sample.end();
        trust.opened(app, dir);
    }
    editor.opened(app);
    if (kind == .file) app.openPreview(path.basename(location), null);
    if (app.recent) |recent| {
        const sample = Timing.measure(app.startup_timing, .recent_record);
        defer sample.end();
        recent.history.record(app.allocator, app.io, recent.dir, owned) catch {
            app.shell.path_notice = .recent_save_failed;
            span.event(.warn, "app.projects.recent_save_failed", .{ .code = base.Code.storage });
        };
        app.shell.recent_projects = recent.history.items();
    }
    app.shell.center.zoomed = false;
    app.window.waker().wake();
    return true;
}

fn closeRequested(app: *Workbench) void {
    if (!editor.canLeave(app)) return;
    close(app);
    editor.closed(app);
    app.window.waker().wake();
}

/// Stops project-scoped work and joins workers before releasing borrowed paths.
pub fn close(app: *Workbench) void {
    trust.closing(app);
    if (app.shell.path_dialog_kind == .create_file) {
        app.shell.path_dialog_open = false;
        app.shell.path_dialog_submit = false;
    }
    const workspace = &app.shell.workspace;
    if (app.worker) |worker| {
        worker.deinit();
        app.allocator.destroy(worker);
    }
    app.worker = null;
    app.startup_preview_generation = null;
    app.startup_title_pending = false;
    app.git_history_request.reset(app);
    app.git_remote.deinit(app);
    @import("workspace_scan_host.zig").clearFinder(app);
    app.finder_requested = false;
    app.file_views.clear(app.allocator);
    app.shell.navigation.deinit();
    app.shell.panel_search.deinit();
    app.shell.panel_search.mode = .project;
    app.shell.outline.deinit();
    app.git_panel_requested = false;
    if (app.shell.git_panel) |*result| result.deinit();
    app.shell.git_panel = null;
    app.shell.git_diff.open = false;
    app.shell.git_actions.reset();
    app.shell.document_nav.open = false;
    app.shell.center.deinit(app.allocator);
    app.shell.hideWorkspace();
    @import("../editor/workspace_preview.zig").clearPreview(app);
    workspace.clearProject(app.allocator);
    if (app.snapshot) |*snapshot| snapshot.deinit();
    app.snapshot = null;
    if (app.selected) |value| app.allocator.free(value);
    app.selected = null;
    app.definition_target = null;
    app.preview_position = null;
    app.shell.preview_position = null;
    app.shell.path_notice = null;
    app.shell.project_name = null;
    app.shell.absolute_root = null;
    app.shell.git_branch = null;
    app.shell.git_worktree = null;
    app.linked_title = null;
    app.git_branch = .{};
    if (app.workspace_path) |value| app.allocator.free(value);
    app.workspace_path = null;
    app.shell.open_failed = false;
}

fn fail(app: *Workbench) void {
    app.shell.open_failed = true;
    app.shell.path_notice = null;
    app.window.waker().wake();
}
