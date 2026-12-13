const std = @import("std");
const ui = @import("zigui_ui");
const settings = @import("autocode_settings_contract");
const Workbench = @import("../../workbench.zig").Workbench;
const Workspace = @import("autocode_shell").Workspace;
const files = @import("autocode_project").editor_file;
const recovery = @import("workspace_recovery.zig");
const backing = @import("workspace_editor_buffer.zig");
const Buffer = backing.Buffer;
const normalize = backing.normalize;
const bom_bytes = backing.bom_bytes;
const editor = @import("workspace_editor.zig");
const save = @import("workspace_editor_save.zig");
const afterFrame = editor.afterFrame;
const beforeFrame = editor.beforeFrame;
const canLeave = editor.canLeave;
const release = editor.release;
const save_format = @import("workspace_save_format.zig");
const prettier = @import("workspace_prettier.zig");
const beginFormatSave = save.beginFormatSave;
const processPendingFormat = save.processPendingFormat;

fn perform(app: *Workbench, action: Workspace.EditAction) void {
    app.shell.workspace.edit_action = action;
    afterFrame(app);
}

test "editor validates bytes and preserves BOM and uniform CRLF" {
    const t = std.testing;
    const gpa = t.allocator;
    const original = bom_bytes ++ "x\r\ny\r\n";
    const text = try normalize(gpa, original);
    defer gpa.free(text.text);
    var buf = try Buffer.init(gpa, .{ .path = "x.txt", .text = text.text, .base = files.digest(original), .bom = text.bom, .crlf = text.crlf }, null, 1);
    defer buf.deinit(gpa);
    try t.expectError(error.InvalidUtf8, buf.value.setText("x\x00"));
    try buf.value.replace(.{ .start = 0, .end = 1 }, "😀", .{ .start = 0, .end = 1 });
    try t.expectError(error.InvalidRange, buf.value.replace(.{ .start = 1, .end = 2 }, "a", .{ .start = 0, .end = 0 }));
    const prefs: settings.editor.Settings = .{};
    const saved = try save_format.encode(gpa, buf.value.text(), buf.bom, buf.crlf, true, &prefs, null);
    defer gpa.free(saved);
    try t.expectEqualStrings(bom_bytes ++ "😀\r\ny\r\n", saved);
    const mixed = try normalize(gpa, "x\r\ny\nold\r");
    defer gpa.free(mixed.text);
    try t.expect(!mixed.crlf);
    try t.expectEqualStrings("x\ny\nold\n", mixed.text);
}

test {
    _ = recovery;
    _ = save_format;
    _ = prettier;
}

test "workspace drafts survive switching and crash recovery; private drafts veto close" {
    const t = std.testing;
    const gpa = t.allocator;
    const io = t.io;
    const Config = @import("autocode_settings").Config;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "project");
    try tmp.dir.createDirPath(io, "config");
    const dir = try tmp.dir.openDir(io, "project", .{});
    defer dir.close(io);
    const config = try tmp.dir.openDir(io, "config", .{});
    defer config.close(io);
    try dir.writeFile(io, .{ .sub_path = "first.txt", .data = "initial\n" });
    try dir.writeFile(io, .{ .sub_path = ".env", .data = "initial secret\n" });
    var root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try dir.realPath(io, &root_buf)];
    var cfg = try Config.load(gpa, io, null);
    defer cfg.deinit();
    cfg.general.trust_all_worktrees = false;
    cfg.general.redact_private_values = false;
    var text = try ui.FakeText.init(gpa);
    defer text.deinit();
    var window: ui.platform.Window = undefined;
    const base = @import("zigui_base");
    var sink = base.MemorySink.init(gpa, io);
    defer sink.deinit();
    var app: Workbench = .{ .allocator = gpa, .config = &cfg, .config_dir = config, .window = &window, .io = io, .log = .init(sink.sink(), base.log.ioClock(&io), .info) };
    try window.init(gpa, text.system(), ui.View.init(&app.shell, @TypeOf(app.shell).view), .{ .visible = false, .gpu = null });
    defer window.deinit();
    defer app.deinit();
    app.open(root);
    app.openPreview("first.txt", null);
    try waitForPreview(&app);
    var tester = try ui.Tester.init(gpa, .{ .size = .{ .w = 600, .h = 320 } });
    defer tester.deinit();
    const space = &app.shell.workspace;
    const view = ui.View.init(space, struct {
        fn draw(model: *Workspace, c: *ui.Context) void {
            model.document(c, .en, 200);
        }
    }.draw);
    tester.frame(view);
    try t.expect(app.shell.security.mode == .restricted);
    try t.expect(!tester.has("Document editor"));
    try t.expect(app.editor.buffers.items.len == 0);
    cfg.general.trust_all_worktrees = true;
    @import("../workspace/workspace_trust.zig").settingsChanged(&app);
    Workbench.beforeFrame(&app);
    tester.frame(view);
    _ = try tester.node("Document editor");
    try tester.click("Document editor");
    tester.key(.a, .{ .ctrl = true });
    tester.typeText("unsaved 😀\n");
    try t.expect(space.edit_field_id != 0);
    try t.expectEqualStrings("unsaved 😀\n", space.edit.?.text());
    afterFrame(&app);
    try t.expect(app.editor.buffers.items[0].journaled);
    app.openPreview(".env", null);
    try waitForPreview(&app);
    try t.expect(space.edit != null);
    try app.editor.buffers.items[1].value.setText("private draft value\n");
    afterFrame(&app);
    cfg.general.redact_private_values = true;
    beforeFrame(&app);
    try t.expect(app.shell.workspace.masked);
    try t.expect(!canLeave(&app));
    const lease = app.editor.lease.?;
    const journal = (try lease.read(gpa, io, config)).?;
    defer journal.deinit();
    try t.expectEqual(@as(usize, 1), journal.value.drafts.len);
    try t.expectEqualStrings("first.txt", journal.value.drafts[0].path);
    perform(&app, .discard);
    try t.expect(canLeave(&app));

    // Simulate process exit after an external change, without saving the public draft.
    @import("../workspace/workspace_locations.zig").close(&app);
    release(&app);
    try dir.writeFile(io, .{ .sub_path = "first.txt", .data = "external change" });
    app.open(root);
    app.openPreview("first.txt", null);
    try waitForPreview(&app);
    try t.expectEqualStrings("unsaved 😀\n", app.editor.buffers.items[0].value.text());
    perform(&app, .save);
    try t.expectEqual(Workspace.EditNote.conflict, space.edit_note.?);
    try t.expect(app.editor.buffers.items[0].dirty);
    perform(&app, .discard);
    cfg.general.restore_unsaved_buffers = false;
    try waitForPreview(&app);
    try t.expectEqualStrings("external change", space.edit.?.text());
    try app.editor.buffers.items[0].value.setText("memory-only draft");
    afterFrame(&app);
    cfg.editor.global[@backingInt(settings.editor.Id.ensure_final_newline_on_save)] = .{ .flag = false };
    try t.expect(!canLeave(&app));
    const saved_generation = space.edit_generation;
    perform(&app, .save);
    try t.expect(space.preview == .loading);
    try t.expectEqualStrings("memory-only draft", space.edit.?.text());
    try t.expect(canLeave(&app));
    const disk = try files.read(gpa, io, root, "first.txt");
    defer gpa.free(disk.bytes);
    try t.expectEqualStrings("memory-only draft", disk.bytes);
    try t.expect((try app.editor.lease.?.read(gpa, io, config)) == null);

    try waitForPreview(&app);
    try t.expectEqual(saved_generation, space.edit_generation);
    const E = settings.editor;
    cfg.editor.global[@backingInt(E.Id.autosave)] = .{ .choice = @backingInt(E.Autosave.after_delay) };
    cfg.editor.global[@backingInt(E.Id.autosave_delay)] = .{ .number = 100 };
    cfg.editor.global[@backingInt(E.Id.line_ending)] = .{ .choice = @backingInt(E.LineEnding.enforce_crlf) };
    cfg.editor.global[@backingInt(E.Id.ensure_final_newline_on_save)] = .{ .flag = true };
    window.ctx.time_ms = 1000;
    try app.editor.buffers.items[0].value.setText("auto  \t");
    afterFrame(&app);
    try t.expect(app.editor.buffers.items[0].dirty);
    window.ctx.time_ms = 1099;
    afterFrame(&app);
    try t.expect(app.editor.buffers.items[0].dirty);
    window.ctx.time_ms = 1100;
    afterFrame(&app);
    try t.expect(!app.editor.buffers.items[0].dirty);
    try t.expectEqualStrings("auto  \t", app.editor.buffers.items[0].value.text());
    const auto_disk = try files.read(gpa, io, root, "first.txt");
    defer gpa.free(auto_disk.bytes);
    try t.expectEqualStrings("auto\r\n", auto_disk.bytes);

    cfg.editor.global[@backingInt(E.Id.autosave)] = .{ .choice = @backingInt(E.Autosave.on_focus_change) };
    app.shell.workspace.edit_field_id = 1;
    window.ctx.focus = 1;
    window.ctx.window_active = true;
    try app.editor.buffers.items[0].value.setText("focus\n");
    afterFrame(&app);
    try t.expect(app.editor.buffers.items[0].dirty);
    window.ctx.focus = 2;
    afterFrame(&app);
    try t.expect(!app.editor.buffers.items[0].dirty);
    const focus_disk = try files.read(gpa, io, root, "first.txt");
    defer gpa.free(focus_disk.bytes);
    try t.expectEqualStrings("focus\r\n", focus_disk.bytes);

    cfg.editor.global[@backingInt(E.Id.autosave)] = .{ .choice = @backingInt(E.Autosave.on_window_change) };
    try app.editor.buffers.items[0].value.setText("window\n");
    afterFrame(&app);
    try t.expect(app.editor.buffers.items[0].dirty);
    window.ctx.window_active = false;
    afterFrame(&app);
    try t.expect(!app.editor.buffers.items[0].dirty);
    const window_disk = try files.read(gpa, io, root, "first.txt");
    defer gpa.free(window_disk.bytes);
    try waitForPreview(&app);
    try t.expectEqualStrings("window\n", space.edit.?.text());
    try dir.writeFile(io, .{ .sub_path = "first.txt", .data = "watch refreshed\n" });
    try waitForContent(&app, "watch refreshed\n");
    try t.expectEqualStrings("watch refreshed\n", space.edit.?.text());
    try t.expectEqualStrings("window\r\n", window_disk.bytes);

    cfg.editor.global[@backingInt(E.Id.format_on_save)] = .{ .choice = @backingInt(E.FormatOnSave.on) };
    app.shell.workspace.lsp.status = .ready;
    const draft = &app.editor.buffers.items[0];
    try draft.value.setText("before formatter\n");
    afterFrame(&app);
    try t.expect(beginFormatSave(&app, draft, true));
    const stale = app.shell.workspace.lsp.format_request.?;
    try draft.value.setText("newer draft\n");
    afterFrame(&app);
    processPendingFormat(&app);
    try t.expect(app.editor.pending_format == null and draft.dirty);
    try t.expect(beginFormatSave(&app, draft, true));
    const current = app.shell.workspace.lsp.format_request.?;
    const edits = [_]@import("autocode_language_contract").State.TextEdit{.{
        .range = .{ .start = .{}, .end = .{ .line = 1 } },
        .text = "formatted\n",
    }};
    var wrong_token = current;
    wrong_token.token = stale.token;
    app.shell.workspace.lsp.format_result = .{ .request = wrong_token, .edits = &edits };
    processPendingFormat(&app);
    try t.expect(app.editor.pending_format != null and draft.dirty);
    window.ctx.time_ms += 2000;
    processPendingFormat(&app);
    try t.expect(app.editor.pending_format == null and !draft.dirty);
    const timed_out_disk = try files.read(gpa, io, root, "first.txt");
    defer gpa.free(timed_out_disk.bytes);
    try t.expectEqualStrings("newer draft\r\n", timed_out_disk.bytes);

    try draft.value.setText("explicit format\n");
    perform(&app, .save);
    const explicit_request = app.shell.workspace.lsp.format_request.?;
    app.shell.workspace.lsp.format_result = .{ .request = explicit_request, .edits = &edits };
    const format_generation = space.edit_generation;
    afterFrame(&app);
    try t.expectEqualStrings("formatted\n", space.edit.?.text());
    const formatted_disk = try files.read(gpa, io, root, "first.txt");
    defer gpa.free(formatted_disk.bytes);
    try t.expectEqualStrings("formatted\r\n", formatted_disk.bytes);
    try waitForPreview(&app);
    try t.expectEqual(format_generation, space.edit_generation);
    try t.expectEqualStrings("formatted\n", space.edit.?.text());
    try t.expect((try draft.value.undo()) != null);
    try t.expectEqualStrings("explicit format\n", draft.value.text());
    app.shell.workspace.lsp.status = .idle;
    window.ctx.window_active = true;
    try app.editor.buffers.items[0].value.setText("do not overwrite");
    afterFrame(&app);
    try dir.writeFile(io, .{ .sub_path = "first.txt", .data = "external edit" });
    window.ctx.window_active = false;
    afterFrame(&app);
    try t.expectEqual(Workspace.EditNote.conflict, app.shell.workspace.edit_note.?);
    try t.expect(app.editor.buffers.items[0].dirty);
    const conflict_disk = try files.read(gpa, io, root, "first.txt");
    defer gpa.free(conflict_disk.bytes);
    try t.expectEqualStrings("external edit", conflict_disk.bytes);
    sink.mutex.lockUncancelable(io);
    defer sink.mutex.unlock(io);
    var seen: [3]bool = @splat(false);
    var traces: std.StringHashMap(void) = .init(gpa);
    defer traces.deinit();
    for (sink.lines.items) |line| {
        if (std.mem.find(u8, line, "app.editor.save_finished") == null) continue;
        try t.expect(std.mem.find(u8, line, "first.txt") == null and std.mem.find(u8, line, "memory-only draft") == null);
        const trace_key = "\"trace\":\"";
        const trace_start = (std.mem.find(u8, line, trace_key) orelse return error.MissingTrace) + trace_key.len;
        const trace = line[trace_start..][0..16];
        try t.expect(!(try traces.getOrPut(trace)).found_existing);
        for ([_][]const u8{ "\"outcome\":\"ok\"", "\"outcome\":\"failed\"", "\"outcome\":\"canceled\"" }, &seen) |field, *found| {
            if (std.mem.find(u8, line, field) != null) found.* = true;
        }
    }
    try t.expectEqual(@as([3]bool, @splat(true)), seen);
}

test "reopening restores a selection and deletion closes only clean documents" {
    const t = std.testing;
    const io = t.io;
    const gpa = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "first.txt", .data = "alpha\nbeta\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "other.txt", .data = "other" });
    var root_bytes: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_bytes[0..try tmp.dir.realPath(io, &root_bytes)];
    var cfg = try @import("autocode_settings").Config.load(gpa, io, null);
    defer cfg.deinit();
    cfg.general.trust_all_worktrees = true;
    cfg.editor.global[@backingInt(settings.editor.Id.close_on_file_delete)] = .{ .flag = true };
    var text = try ui.FakeText.init(gpa);
    defer text.deinit();
    var window: ui.platform.Window = undefined;
    var app: Workbench = .{ .allocator = gpa, .config = &cfg, .window = &window, .io = io, .log = .disabled };
    try window.init(gpa, text.system(), ui.View.init(&app.shell, @TypeOf(app.shell).view), .{ .visible = false, .gpu = null });
    defer window.deinit();
    defer app.deinit();
    app.open(root);
    app.openPreview("first.txt", null);
    try waitForPreview(&app);
    var tester = try ui.Tester.init(gpa, .{ .size = .{ .w = 600, .h = 320 } });
    defer tester.deinit();
    const space = &app.shell.workspace;
    const view = ui.View.init(space, struct {
        fn draw(model: *Workspace, c: *ui.Context) void {
            model.document(c, .en, 200);
        }
    }.draw);
    tester.frame(view);
    try tester.click("Document editor");
    tester.key(.a, .{ .ctrl = true });
    app.openPreview("other.txt", null);
    try waitForPreview(&app);
    app.openPreview("first.txt", null);
    try waitForPreview(&app);
    tester.frame(view);
    try t.expectEqual(ui.EditRange{ .start = 0, .end = 11 }, space.view_state.selection);

    try tmp.dir.deleteFile(io, "first.txt");
    try waitForDelete(&app, false);
    try t.expect(app.selected == null);
    try t.expectEqualStrings("other.txt", space.open_request.?);
    Workbench.afterFrame(&app);
    try waitForPreview(&app);
    try t.expectEqualStrings("other.txt", app.selected.?);
    try space.edit.?.setText("unsaved");
    try tmp.dir.deleteFile(io, "other.txt");
    try waitForDelete(&app, true);
    try t.expect(app.shell.workspace_open);
    try t.expectEqualStrings("unsaved", space.edit.?.text());
}

test "restoring a session skips an identical write but persists a changed selection and close" {
    const t = std.testing;
    const io = t.io;
    const gpa = t.allocator;
    const session = @import("workspace_editor_session.zig");
    const locations = @import("../workspace/workspace_locations.zig");
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "project");
    const dir = try tmp.dir.openDir(io, "project", .{});
    defer dir.close(io);
    try dir.writeFile(io, .{ .sub_path = "first.txt", .data = "first" });
    try dir.writeFile(io, .{ .sub_path = "second.txt", .data = "second" });
    var root_bytes: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_bytes[0..try dir.realPath(io, &root_bytes)];
    const startup_file = "workspace-startup.json";
    const initial: recovery.Startup = .{
        .last_workspace = root,
        .session_root = root,
        .selected = "first.txt",
        .document_open = true,
        .pane = .document,
    };
    const json = try std.json.Stringify.valueAlloc(gpa, initial, .{ .whitespace = .indent_2 });
    defer gpa.free(json);
    try tmp.dir.writeFile(io, .{ .sub_path = startup_file, .data = json });

    var cfg = try @import("autocode_settings").Config.load(gpa, io, null);
    defer cfg.deinit();
    cfg.general.restore_on_startup = .last_session;
    var text = try ui.FakeText.init(gpa);
    defer text.deinit();
    var window: ui.platform.Window = undefined;
    var app: Workbench = .{ .allocator = gpa, .config = &cfg, .config_dir = tmp.dir, .window = &window, .io = io, .log = .disabled };
    try window.init(gpa, text.system(), ui.View.init(&app.shell, @TypeOf(app.shell).view), .{ .visible = false, .gpu = null });
    defer window.deinit();
    defer app.deinit();

    session.restore(&app);
    try t.expectEqualStrings("first.txt", app.selected.?);
    try t.expect(app.shell.workspace_open);
    afterFrame(&app);
    const unchanged = try tmp.dir.readFileAlloc(io, startup_file, gpa, .limited(64 * 1024));
    defer gpa.free(unchanged);
    try t.expectEqualStrings(json, unchanged);

    app.openPreview("second.txt", null);
    const changed = (try recovery.loadStartup(gpa, io, tmp.dir)).?;
    defer changed.deinit();
    try t.expectEqualStrings("second.txt", changed.value.selected.?);
    try t.expect(changed.value.document_open);

    locations.close(&app);
    editor.closed(&app);
    const closed = (try recovery.loadStartup(gpa, io, tmp.dir)).?;
    defer closed.deinit();
    try t.expectEqualStrings(root, closed.value.last_workspace.?);
    try t.expect(closed.value.session_root == null and closed.value.selected == null and !closed.value.document_open);

    // Switching restore mode does change the session: reopen the project only.
    try recovery.saveStartup(io, tmp.dir, initial);
    cfg.general.restore_on_startup = .last_workspace;
    session.restore(&app);
    afterFrame(&app);
    const project_only = (try recovery.loadStartup(gpa, io, tmp.dir)).?;
    defer project_only.deinit();
    try t.expectEqualStrings(root, project_only.value.session_root.?);
    try t.expect(project_only.value.selected == null and !project_only.value.document_open);
}

fn waitForDelete(app: *Workbench, dirty: bool) !void {
    const deadline = std.Io.Timestamp.now(app.io, .awake).addDuration(.fromSeconds(3));
    while (true) {
        Workbench.beforeFrame(app);
        if (if (dirty) app.shell.workspace.preview == .failed else app.selected == null) return;
        if (std.Io.Timestamp.now(app.io, .awake).nanoseconds >= deadline.nanoseconds) return error.DeleteTimedOut;
        try app.io.sleep(.fromMilliseconds(5), .awake);
    }
}

fn waitForPreview(app: *Workbench) !void {
    const io = app.io;
    const deadline = std.Io.Timestamp.now(io, .awake).addDuration(.fromSeconds(3));
    while (true) {
        Workbench.beforeFrame(app);
        switch (app.shell.workspace.preview) {
            .lines => return,
            .loading => {},
            else => return error.PreviewFailed,
        }
        if (std.Io.Timestamp.now(io, .awake).nanoseconds >= deadline.nanoseconds) return error.PreviewTimedOut;
        try io.sleep(.fromMilliseconds(5), .awake);
    }
}

fn waitForContent(app: *Workbench, expected: []const u8) !void {
    const io = app.io;
    const deadline = std.Io.Timestamp.now(io, .awake).addDuration(.fromSeconds(3));
    while (true) {
        Workbench.beforeFrame(app);
        if (app.bytes) |bytes| if (std.mem.eql(u8, bytes, expected)) return;
        if (std.Io.Timestamp.now(io, .awake).nanoseconds >= deadline.nanoseconds) return error.PreviewTimedOut;
        try io.sleep(.fromMilliseconds(5), .awake);
    }
}
