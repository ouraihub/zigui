//! Behavioral tests for workspace location routing.
const std = @import("std");
const base = @import("zigui_base");
const Workbench = @import("../../workbench.zig").Workbench;
const Kind = @import("autocode_shell").Shell.OpenKind;
const Options = @import("../../startup/startup_cli.zig").Options;
const path = std.Io.Dir.path;
const trust = @import("workspace_trust.zig");
const tree = @import("workspace_tree_host.zig");
const locations = @import("workspace_locations.zig");
const finalPath = @import("workspace_location_paths.zig").finalPath;
const resolve = @import("workspace_location_paths.zig").resolve;
const validPath = @import("workspace_location_paths.zig").validPath;
const absolutePath = @import("workspace_location_paths.zig").absolutePath;
const routing = @import("../../platform/windows/window_routing.zig");
const startupTarget = @import("workspace_location_paths.zig").startupTarget;

test {
    _ = routing;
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
        .settings_changed = @import("../settings/settings_projection.zig").settingsChanged,
    };
    defer window.deinit();
    defer app.deinit();

    locations.apply(&app, .folder, first);
    const worker = app.worker orelse return error.ProjectNotOpened;
    locations.apply(&app, .file, local);
    try expectPreview(&app, "first preview");
    try t.expectEqual(worker, app.worker.?);
    try t.expectEqualStrings("src/甲.txt", app.selected.?);
    locations.apply(&app, .file, null);
    try t.expectEqualStrings("first preview", app.shell.workspace.preview.lines[0]);
    const generation = app.generation.value;
    cfg.general.reveal_if_open = true;
    app.shell.hideWorkspace();
    locations.apply(&app, .file, local);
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
    locations.apply(&app, .folder, "relative");
    try t.expect(app.shell.open_failed);
    try t.expectEqual(worker, app.worker.?);

    // A write invalidates both the displayed snapshot and scans that started before it.
    const Update = @import("autocode_project").WorkerUpdate;
    app.git_panel_request.invalidateAfterWrite(&app, false);
    var latest: Update = .{ .git_panel = .unsupported, .git_panel_generation = app.git_panel_request.generation.value };
    defer latest.deinit(gpa);
    app.git_panel_request.receive(&app, &latest);
    try t.expect(app.shell.git_panel.? == .unsupported and latest.git_panel == null);
    var stale: Update = .{ .git_panel = .unavailable, .git_panel_generation = app.git_panel_request.generation.value };
    defer stale.deinit(gpa);
    app.git_panel_request.invalidateAfterWrite(&app, false);
    app.git_panel_request.receive(&app, &stale);
    try t.expect(app.shell.git_panel == null and stale.git_panel != null);
    stale.git_panel_generation = app.git_panel_request.generation.value;
    locations.apply(&app, .file, outside);
    app.git_panel_request.receive(&app, &stale);
    try t.expect(app.shell.git_panel == null and stale.git_panel != null);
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
    try t.expect(locations.handle(&app));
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
