//! Path selection and UI-thread ownership of the active project.
const std = @import("std");
const base = @import("zigui_base");
const project = @import("autocode_project");
const Workbench = @import("workbench.zig").Workbench;
const Kind = @import("autocode_shell").Shell.OpenKind;
const Options = @import("startup_cli.zig").Options;
const routing = @import("platform/windows/window_routing.zig");
const trust = @import("workspace_trust.zig");
const editor = @import("workspace_editor.zig");
const path = std.Io.Dir.path;
const tree = @import("workspace_tree_host.zig");

pub const Target = struct {
    kind: Kind,
    path: []u8,

    pub fn deinit(self: Target, gpa: std.mem.Allocator) void {
        gpa.free(self.path);
    }
};

pub fn startupTarget(gpa: std.mem.Allocator, io: std.Io, options: Options) !?Target {
    const location = options.openPath() orelse return null;
    return try resolve(gpa, io, if (options.workspace != null) .folder else null, location);
}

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
    @import("title_worktree_host.zig").loadPicker(app);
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
    @import("workspace_editor_save.zig").saveCopy(app, path_value) catch {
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

fn resolve(gpa: std.mem.Allocator, io: std.Io, kind: ?Kind, location: []const u8) !Target {
    const Dir = std.Io.Dir;
    if (!validPath(location)) return error.InvalidLocation;
    const file = try Dir.cwd().openFile(io, location, .{ .follow_symlinks = false });
    defer file.close(io);
    var storage: [Dir.max_path_bytes]u8 = undefined;
    const actual: Kind = switch ((try file.stat(io)).kind) {
        .directory => .folder,
        .file => .file,
        else => return error.InvalidLocation,
    };
    if (kind != null and actual != kind.?) return error.InvalidLocation;
    const canonical = storage[0..try finalPath(file.handle, &storage)];
    if (!absolutePath(canonical) or !validPath(canonical)) return error.InvalidLocation;
    return .{ .kind = actual, .path = try gpa.dupe(u8, canonical) };
}

fn validPath(location: []const u8) bool {
    if (location.len == 0 or location.len > std.Io.Dir.max_path_bytes or
        !std.unicode.utf8ValidateSlice(location) or
        std.mem.indexOfAny(u8, location, "\x00\r\n\"*?|<>") != null) return false;
    switch (path.getWin32PathType(u8, location)) {
        .drive_absolute => if (!std.ascii.isAlphabetic(location[0]) or std.mem.indexOfScalar(u8, location[2..], ':') != null) return false,
        .drive_relative, .root_local_device, .local_device => return false,
        else => if (std.mem.indexOfScalar(u8, location, ':') != null) return false,
    }
    return true;
}

fn absolutePath(location: []const u8) bool {
    return switch (path.getWin32PathType(u8, location)) {
        .drive_absolute, .unc_absolute => true,
        else => false,
    };
}

// Win32's normalized name expands 8.3 aliases. Strip the long-path prefix from the
// returned drive/UNC name; std.Io already handles long paths at the filesystem boundary.
fn finalPath(file_handle: std.os.windows.HANDLE, out: []u8) !usize {
    var wide: [std.os.windows.PATH_MAX_WIDE]u16 = undefined;
    const len = GetFinalPathNameByHandleW(file_handle, &wide, wide.len, 0);
    if (len == 0 or len >= wide.len) return error.InvalidLocation;
    const unc = std.unicode.utf8ToUtf16LeStringLiteral("\\\\?\\UNC\\");
    const dos = std.unicode.utf8ToUtf16LeStringLiteral("\\\\?\\");
    var start: usize = 0;
    if (std.mem.startsWith(u16, wide[0..len], unc)) {
        start = unc.len - 2;
        wide[start..][0..2].* = .{ '\\', '\\' };
    } else if (std.mem.startsWith(u16, wide[0..len], dos)) start = dos.len;
    if (std.unicode.calcWtf8Len(wide[start..len]) > out.len) return error.InvalidLocation;
    return std.unicode.utf16LeToUtf8(out, wide[start..len]);
}

extern "kernel32" fn GetFinalPathNameByHandleW(std.os.windows.HANDLE, [*]u16, u32, u32) callconv(.winapi) u32;

/// Null is a canceled selection. Confirms the new root before releasing the old project.
pub fn apply(app: *Workbench, kind: Kind, picked: ?[]const u8) void {
    const logging = @import("operation_log.zig");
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
    const logging = @import("operation_log.zig");
    var span = logging.start(app.log, &app.io, "app.workspace.open_started");
    const guard = span.context().trace.associatePanic();
    defer guard.restore();
    const result = openResolved(app, kind, location, &span);
    span.finish("app.workspace.open_finished", openOutcome(result), .{ .kind = kind });
    _ = try result;
}

fn openOutcome(result: anyerror!bool) base.log.Outcome {
    const opened = result catch |err| return @import("operation_log.zig").failure(err, .storage);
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
    const Timing = @import("startup_timing.zig").Timing;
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

fn within(root: []const u8, file: []const u8) ?[]const u8 {
    const prefix = std.mem.trimEnd(u8, root, "/\\");
    if (file.len <= prefix.len + 1 or !path.isSep(file[prefix.len])) return null;
    for (prefix, file[0..prefix.len]) |a, b| {
        if (a != b and !(path.isSep(a) and path.isSep(b))) return null;
    }
    return file[prefix.len + 1 ..];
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
    app.clearPreview();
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

test "file selection reuses a project; switching and canceling do not mix previews" {
    const t = std.testing;
    const ui = @import("zigui_ui");
    const settings = @import("autocode_settings");
    const History = @import("recent_projects.zig").History;
    const io = t.io;
    const gpa = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "first/src");
    try tmp.dir.createDirPath(io, "second");
    try tmp.dir.createDirPath(io, "first/.git");
    try tmp.dir.createDirPath(io, "second/.git");
    try tmp.dir.writeFile(io, .{ .sub_path = "first/src/甲.txt", .data = "first preview" });
    try tmp.dir.writeFile(io, .{ .sub_path = "second/乙.txt", .data = "second preview" });
    var root_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_storage[0..try finalPath(tmp.dir.handle, &root_storage)];
    const first = try path.join(gpa, &.{ root, "first" });
    defer gpa.free(first);
    const local = try path.join(gpa, &.{ first, "src", "甲.txt" });
    defer gpa.free(local);
    const outside = try path.join(gpa, &.{ root, "second", "乙.txt" });
    defer gpa.free(outside);
    var cfg = try settings.Config.load(gpa, io, null);
    defer cfg.deinit();
    cfg.general.use_system_prompts = false;
    var recent: History = .{};
    defer recent.deinit(gpa);
    var text = try ui.FakeText.init(gpa);
    defer text.deinit();
    var window: ui.platform.Window = undefined;
    var sink = base.MemorySink.init(gpa, io);
    defer sink.deinit();
    var app: Workbench = .{
        .allocator = gpa,
        .config = &cfg,
        .window = &window,
        .log = .init(sink.sink(), base.log.ioClock(&io), .info),
        .io = io,
        .recent = .{ .history = &recent, .dir = tmp.dir },
        .shell = .{ .locale = .en },
    };
    try window.init(gpa, text.system(), ui.View.init(&app.shell, @TypeOf(app.shell).view), .{
        .visible = false,
        .gpu = null,
    });
    window.frame_hooks = .{
        .ptr = &app,
        .before = Workbench.beforeFrame,
        .after = Workbench.afterFrame,
        .settings_changed = @import("settings_window.zig").settingsChanged,
    };
    defer window.deinit();
    defer app.deinit();

    apply(&app, .folder, first);
    const worker = app.worker orelse return error.ProjectNotOpened;
    apply(&app, .file, local);
    try expectPreview(&app, "first preview");
    try t.expectEqual(worker, app.worker.?);
    try t.expectEqualStrings("src/甲.txt", app.selected.?);
    apply(&app, .file, null);
    try t.expectEqualStrings("first preview", app.shell.workspace.preview.lines[0]);
    const generation = app.generation.value;
    cfg.general.reveal_if_open = true;
    app.shell.hideWorkspace();
    apply(&app, .file, local);
    try t.expect(app.shell.workspace_open);
    try t.expectEqual(generation, app.generation.value);
    try t.expectEqualStrings("first preview", app.shell.workspace.preview.lines[0]);
    cfg.general.reveal_if_open = false;
    try tmp.dir.writeFile(io, .{ .sub_path = "first/hit.txt", .data = "header\nneedle here" });
    // Search the selected project through the same hidden window hooks as the app.
    if (app.shell.workspace.status != .ready) return error.ProjectNotReady;
    window.ctx.input.pushKey(.{ .key = .f, .mods = .{ .ctrl = true, .shift = true } });
    window.frame();
    try t.expect(app.shell.searchPanelOpen());
    try t.expect(app.shell.panel_search.query != null);
    window.ctx.input.pushText("NEEDLE");
    window.frame();
    try t.expectEqualStrings("NEEDLE", app.shell.panel_search.query.?.text());
    window.ctx.input.pushKey(.{ .key = .enter });
    window.frame();
    const deadline = std.Io.Timestamp.now(io, .awake).addDuration(.fromSeconds(3));
    while (app.shell.panel_search.search == .running) {
        if (std.Io.Timestamp.now(io, .awake).nanoseconds >= deadline.nanoseconds)
            return error.SearchTimedOut;
        try io.sleep(.fromMilliseconds(5), .awake);
        window.frame();
    }
    try t.expect(app.shell.panel_search.search == .result);
    const hits = app.shell.panel_search.search.result.hits;
    try t.expectEqual(@as(usize, 1), hits.len);
    try t.expectEqualStrings("hit.txt", hits[0].path);
    window.ctx.input.pushKey(.{ .key = .enter });
    window.frame();
    try expectPreview(&app, "header");
    try t.expectEqualStrings("hit.txt", app.selected.?);
    try t.expectEqual(@as(usize, 1), app.shell.workspace.navigation.?.line);
    try t.expect(app.shell.searchPanelOpen());
    apply(&app, .folder, "relative");
    try t.expect(app.shell.open_failed);
    try t.expectEqual(worker, app.worker.?);
    apply(&app, .file, outside);
    try expectPreview(&app, "second preview");
    try t.expectEqualStrings("second", app.shell.project_name.?);
    try t.expect(!app.shell.open_failed);
    var outcomes: [3]bool = @splat(false);
    var traces: std.AutoHashMap(u64, void) = .init(gpa);
    defer traces.deinit();
    {
        sink.mutex.lockUncancelable(io);
        defer sink.mutex.unlock(io);
        for (sink.lines.items) |line| {
            if (std.mem.find(u8, line, "app.workspace.open_finished") == null) continue;
            const record = try std.json.parseFromSlice(struct { trace: []const u8, outcome: []const u8 }, gpa, line, .{ .ignore_unknown_fields = true });
            defer record.deinit();
            const trace = try std.fmt.parseInt(u64, record.value.trace, 16);
            try t.expect(trace != 0 and !traces.contains(trace));
            try traces.put(trace, {});
            for ([_][]const u8{ "ok", "failed", "canceled" }, &outcomes) |name, *seen| {
                if (std.mem.eql(u8, record.value.outcome, name)) seen.* = true;
            }
            try t.expect(std.mem.find(u8, line, "first preview") == null and std.mem.find(u8, line, "relative") == null);
        }
    }
    try t.expectEqual(@as([3]bool, @splat(true)), outcomes);
    var reloaded = try History.load(gpa, io, tmp.dir);
    defer reloaded.deinit(gpa);
    try t.expectEqual(@as(usize, 2), reloaded.items().len);
    app.shell.recent_projects = reloaded.items();
    window.ctx.input.pushKey(.{ .key = .r, .mods = .{ .ctrl = true } });
    window.frame();
    window.ctx.input.pushText("first");
    window.frame();
    window.ctx.input.pushKey(.{ .key = .enter });
    window.frame();
    try t.expectEqualStrings("second", app.shell.project_name.?);
    try confirmPendingLocation(&app);
    try t.expectEqualStrings(first, app.workspace_path.?);
    const ready = std.Io.Timestamp.now(io, .awake).addDuration(.fromSeconds(3));
    while (app.shell.workspace.status == .loading) {
        if (std.Io.Timestamp.now(io, .awake).nanoseconds >= ready.nanoseconds)
            return error.ProjectNotReady;
        try io.sleep(.fromMilliseconds(5), .awake);
        window.frame();
    }
    try t.expect(app.shell.workspace.status == .ready);
    window.ctx.input.pushKey(.{ .key = .p, .mods = .{ .ctrl = true } });
    window.frame();
    window.ctx.input.pushText("src/甲.txt:1:3");
    window.frame();
    window.ctx.input.pushKey(.{ .key = .enter });
    window.frame();
    try expectPreview(&app, "first preview");
    try t.expectEqual(@as(usize, 2), app.shell.workspace.navigation.?.start);
    const current = app.worker.?;
    const missing = try path.join(gpa, &.{ root, "missing-project" });
    defer gpa.free(missing);
    app.shell.recent_projects = &.{missing};
    window.ctx.input.pushKey(.{ .key = .r, .mods = .{ .ctrl = true } });
    window.frame();
    window.ctx.input.pushKey(.{ .key = .enter });
    window.frame();
    try t.expect(app.shell.open_failed);
    try t.expectEqual(current, app.worker.?);
    app.shell.general.use_system_path_prompts = false;
    app.shell.open_location = .file;
    window.frame();
    window.frame();
    try t.expect(app.shell.path_dialog_open);
    try app.shell.path_dialog_value.?.setText(missing);
    app.shell.path_dialog_submit = true;
    window.frame();
    try t.expect(app.shell.path_dialog_open and app.shell.path_dialog_failed);
    try t.expectEqual(current, app.worker.?);
    const quoted = try std.fmt.allocPrint(gpa, "\"{s}\"", .{local});
    defer gpa.free(quoted);
    try app.shell.path_dialog_value.?.setText(quoted);
    app.shell.path_dialog_submit = true;
    window.frame();
    try t.expect(!app.shell.path_dialog_open and !app.shell.open_failed);
    try expectPreview(&app, "first preview");
    try t.expectEqualStrings("src/甲.txt", app.selected.?);
    try t.expectError(error.RestrictedWorkspace, tree.createFile(&app, "restricted.txt"));
    cfg.general.trust_all_worktrees = true;
    trust.settingsChanged(&app);
    try t.expectError(error.RestrictedWorkspace, tree.createFile(&app, "secrets.yml"));
    try t.expectError(error.InvalidLocation, tree.createFile(&app, "../escape.txt"));
    const create = @backingInt(settings.editor.Id.project_panel_auto_open_on_create);
    cfg.editor.global[create] = .{ .flag = false };
    try tree.createFile(&app, "src/new.txt");
    try t.expectEqualStrings("src/甲.txt", app.selected.?);
    const new_file = try tmp.dir.statFile(io, "first/src/new.txt", .{});
    try t.expectEqual(@as(u64, 0), new_file.size);
    try t.expectError(error.PathAlreadyExists, tree.createFile(&app, "src/new.txt"));
    cfg.editor.global[create] = .{ .flag = true };
    try tree.createFile(&app, "opened.txt");
    try t.expectEqualStrings("opened.txt", app.selected.?);
    try tree.testActions(&app, tmp.dir);
    app.shell.open_location = .close_project;
    try t.expect(handle(&app));
    try t.expect(app.worker != null);
    try confirmPendingLocation(&app);
    try t.expect(app.worker == null and app.shell.workspace.status == .absent);

    const bad = try path.join(gpa, &.{ root, "first", "missing.txt" });
    defer gpa.free(bad);
    try t.expectError(error.FileNotFound, resolve(gpa, io, .file, bad));
    try t.expectError(error.InvalidLocation, resolve(gpa, io, .file, first));
    try t.expect(!validPath("C:\\a.txt:stream"));
    try t.expect(!validPath("C:drive-relative"));
    try t.expect(!validPath("\\\\.\\NUL"));
    try t.expect(!absolutePath("\\root-relative"));
    const local_z = try gpa.dupeSentinel(u8, local, 0);
    defer gpa.free(local_z);
    const cli = try Options.parse(&.{ "autocode", "--new-window", local_z });
    const target = (try startupTarget(gpa, io, cli)).?;
    defer target.deinit(gpa);
    try t.expectEqual(Kind.file, target.kind);
    try t.expectEqualStrings(local, target.path);
}

fn confirmPendingLocation(app: *Workbench) !void {
    try std.testing.expect(app.shell.security.prompt.kind != null and app.shell.security.prompt.open);
    app.shell.security.prompt.open = false;
    app.shell.security.prompt.result = .confirm;
    app.window.frame();
    app.window.frame();
}

test {
    _ = routing;
}

fn expectPreview(app: *Workbench, expected: []const u8) !void {
    const t = std.testing;
    const deadline = std.Io.Timestamp.now(t.io, .awake).addDuration(.fromSeconds(3));
    while (true) {
        Workbench.beforeFrame(app);
        switch (app.shell.workspace.preview) {
            .lines => |lines| return t.expectEqualStrings(expected, lines[0]),
            .loading => {},
            else => return error.PreviewFailed,
        }
        if (std.Io.Timestamp.now(t.io, .awake).nanoseconds >= deadline.nanoseconds)
            return error.PreviewTimedOut;
        try t.io.sleep(.fromMilliseconds(5), .awake);
    }
}
