//! Native file/folder choices and UI-thread ownership of the active project.
const std = @import("std");
const base = @import("zigui_base");
const project = @import("autocode_project");
const Workbench = @import("workbench.zig").Workbench;
const Kind = @import("autocode_shell").Shell.OpenKind;
const path = std.Io.Dir.path;

pub fn handle(app: *Workbench) bool {
    if (app.shell.recent_request) |picked| {
        app.shell.recent_request = null;
        apply(app, .folder, picked);
        return true;
    }
    const kind = app.shell.open_location orelse return false;
    app.shell.open_location = null;
    if (kind == .close_project) {
        close(app);
        app.window.waker().wake();
        return true;
    }
    const title = app.shell.locale.text(if (kind == .file) .open_file else .open_folder);
    const picked = app.window.pickPath(app.allocator, title, if (kind == .file) .file else .folder) catch {
        fail(app);
        return true;
    };
    defer if (picked) |value| app.allocator.free(value);
    if (!app.window.closed) apply(app, kind, picked);
    return true;
}

/// Null is a canceled selection. Confirms the new root before releasing the old project.
pub fn apply(app: *Workbench, kind: Kind, picked: ?[]const u8) void {
    const location = picked orelse return;
    open(app, kind, location) catch fail(app);
}

fn open(app: *Workbench, kind: Kind, location: []const u8) !void {
    if (!path.isAbsolute(location) or std.mem.indexOfScalar(u8, location, 0) != null or
        !std.unicode.utf8ValidateSlice(location))
        return error.InvalidLocation;
    const root = switch (kind) {
        .folder => location,
        .file => path.dirname(location) orelse return error.InvalidLocation,
        .close_project => return error.InvalidLocation,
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
            return;
        }
    };
    const dir = try std.Io.Dir.openDirAbsolute(app.io, root, .{ .follow_symlinks = false, .iterate = true });
    defer dir.close(app.io);
    if ((try dir.stat(app.io)).kind != .directory) return error.InvalidLocation;
    const owned = try app.allocator.dupe(u8, root);
    errdefer app.allocator.free(owned);
    const worker = try app.allocator.create(project.Worker);
    errdefer app.allocator.destroy(worker);
    try worker.start(app.allocator, app.io, owned, app.window.waker());
    close(app);
    app.workspace_path = owned;
    app.worker = worker;
    app.shell.project_name = path.basename(owned);
    app.shell.workspace.status = .loading;
    app.shell.showProjectSidebar();
    if (kind == .file) app.openPreview(path.basename(location), null);
    if (app.recent) |recent| {
        recent.history.record(app.allocator, app.io, recent.dir, owned) catch {
            app.shell.path_notice = .recent_save_failed;
            app.log.warn("app.projects.recent_save_failed", .{ .code = base.Code.storage });
        };
        app.shell.recent_projects = recent.history.items();
    }
    app.window.waker().wake();
}

fn within(root: []const u8, file: []const u8) ?[]const u8 {
    const prefix = std.mem.trimEnd(u8, root, "/\\");
    if (file.len <= prefix.len + 1 or !path.isSep(file[prefix.len])) return null;
    for (prefix, file[0..prefix.len]) |a, b| {
        if (a != b and !(path.isSep(a) and path.isSep(b))) return null;
    }
    return file[prefix.len + 1 ..];
}

/// Joins workers before freeing borrowed paths. Leaves the conversation and terminal intact.
pub fn close(app: *Workbench) void {
    if (app.shell.conversation) |chat| {
        app.agent.stop(chat);
        chat.projectChanged();
    }
    const workspace = &app.shell.workspace;
    app.language.reset(&workspace.lsp, app.allocator);
    if (app.worker) |worker| {
        worker.deinit();
        app.allocator.destroy(worker);
    }
    app.worker = null;
    app.shell.navigation.deinit();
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
    if (app.workspace_path) |value| app.allocator.free(value);
    app.workspace_path = null;
    app.shell.open_failed = false;
}

fn fail(app: *Workbench) void {
    app.shell.open_failed = true;
    app.shell.path_notice = null;
    app.log.warn("app.workspace.open_failed", .{ .code = base.Code.unavailable });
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
    try tmp.dir.writeFile(io, .{ .sub_path = "first/src/甲.txt", .data = "first preview" });
    try tmp.dir.writeFile(io, .{ .sub_path = "second/乙.txt", .data = "second preview" });
    var root_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_storage[0..try tmp.dir.realPath(io, &root_storage)];
    const first = try path.join(gpa, &.{ root, "first" });
    defer gpa.free(first);
    const local = try path.join(gpa, &.{ first, "src", "甲.txt" });
    defer gpa.free(local);
    const outside = try path.join(gpa, &.{ root, "second", "乙.txt" });
    defer gpa.free(outside);
    var cfg = try settings.Config.load(gpa, io, null);
    defer cfg.deinit();
    var recent: History = .{};
    defer recent.deinit(gpa);
    var text = try ui.FakeText.init(gpa);
    defer text.deinit();
    var window: ui.platform.Window = undefined;
    var app: Workbench = .{
        .allocator = gpa,
        .config = &cfg,
        .window = &window,
        .log = .disabled,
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
    try tmp.dir.writeFile(io, .{ .sub_path = "first/hit.txt", .data = "header\nneedle here" });
    // Search the selected project through the same hidden window hooks as the app.
    if (app.shell.workspace.status != .ready) return error.ProjectNotReady;
    window.ctx.input.pushKey(.{ .key = .f, .mods = .{ .ctrl = true, .shift = true } });
    window.frame();
    try t.expect(app.shell.navigation.open);
    window.ctx.input.pushText("NEEDLE");
    window.frame();
    window.ctx.input.pushKey(.{ .key = .enter });
    window.frame();
    const deadline = std.Io.Timestamp.now(io, .awake).addDuration(.fromSeconds(3));
    while (app.shell.navigation.search == .running) {
        if (std.Io.Timestamp.now(io, .awake).nanoseconds >= deadline.nanoseconds)
            return error.SearchTimedOut;
        try io.sleep(.fromMilliseconds(5), .awake);
        window.frame();
    }
    try t.expect(app.shell.navigation.search == .result);
    const hits = app.shell.navigation.search.result.hits;
    try t.expectEqual(@as(usize, 1), hits.len);
    try t.expectEqualStrings("hit.txt", hits[0].path);
    window.ctx.input.pushKey(.{ .key = .enter });
    window.frame();
    try expectPreview(&app, "header");
    try t.expectEqualStrings("hit.txt", app.selected.?);
    try t.expectEqual(@as(usize, 1), app.shell.workspace.navigation.?.line);
    try t.expect(!app.shell.navigation.open);
    apply(&app, .folder, "relative");
    try t.expect(app.shell.open_failed);
    try t.expectEqual(worker, app.worker.?);
    apply(&app, .file, outside);
    try expectPreview(&app, "second preview");
    try t.expectEqualStrings("second", app.shell.project_name.?);
    try t.expect(!app.shell.open_failed);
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
    try t.expectEqualStrings("src/甲.txt", app.selected.?);
    app.shell.open_location = .close_project;
    try t.expect(handle(&app));
    try t.expect(app.worker == null and app.shell.workspace.status == .absent);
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
