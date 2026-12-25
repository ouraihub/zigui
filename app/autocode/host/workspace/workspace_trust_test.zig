//! Behavioral tests for workspace trust flows.
const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const Security = @import("autocode_shell").WorkspaceSecurity;
const Prompt = Security.Prompt;
const Workbench = @import("../../workbench.zig").Workbench;
const Shell = @import("autocode_shell").Shell;
const trust = @import("workspace_trust.zig");
const store = @import("workspace_trust_store.zig");
const Decision = store.Decision;
const save = store.save;
const lookup = store.lookup;
const State = trust.State;
const mode = trust.mode;
const refresh = trust.refresh;
const handle = trust.handle;
const takeBlanket = trust.takeBlanket;

test "persisted workspace decisions match exact identity and deny overrides blanket trust" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const parent = if (@import("builtin").os.tag == .windows) "C:\\project" else "/project";
    const child = if (@import("builtin").os.tag == .windows) "C:\\project\\child" else "/project/child";
    var state: State = .{ .root = @constCast(parent) };
    try t.expectEqual(Security.Mode.restricted, mode(&state, true, false));
    try t.expectEqual(Security.Mode.blanket, mode(&state, true, true));
    try save(t.allocator, t.io, tmp.dir, .{ .path = parent, .inode = 2, .decision = .trusted });
    try t.expectEqual(Decision.trusted, (try lookup(t.allocator, t.io, tmp.dir, parent, 2)).?);
    try t.expectEqual(null, try lookup(t.allocator, t.io, tmp.dir, parent, 1));
    try t.expectEqual(null, try lookup(t.allocator, t.io, tmp.dir, child, 2));
    try save(t.allocator, t.io, tmp.dir, .{ .path = parent, .inode = 2, .decision = .restricted });
    state.decision = try lookup(t.allocator, t.io, tmp.dir, parent, 2);
    try t.expectEqual(Security.Mode.restricted, mode(&state, true, true));
    try t.expectEqual(Decision.restricted, (try lookup(t.allocator, t.io, tmp.dir, child, 2)).?);
    try save(t.allocator, t.io, tmp.dir, .{ .path = child, .inode = 2, .decision = .trusted });
    try t.expectEqual(Decision.trusted, (try lookup(t.allocator, t.io, tmp.dir, child, 2)).?);
}

test "restricted project browses files, consumes tool intents, and requires a fresh trust choice" {
    const t = std.testing;
    const ui = @import("zigui_ui");
    const settings = @import("autocode_settings");
    const locations = @import("workspace_locations.zig");
    const click = @import("../../startup/startup_smoke.zig").clickWindow;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "project/child");
    try tmp.dir.createDirPath(t.io, "data");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "project/main.zig", .data = "const fixture = true;" });
    const dir = try tmp.dir.openDir(t.io, "data", .{});
    defer dir.close(t.io);
    const file = try tmp.dir.realPathFileAlloc(t.io, "project/main.zig", t.allocator);
    defer t.allocator.free(file);
    const parent = Dir.path.dirname(file).?;
    const child = try Dir.path.join(t.allocator, &.{ parent, "child" });
    defer t.allocator.free(child);
    var cfg = try settings.Config.load(t.allocator, t.io, dir);
    defer cfg.deinit();
    cfg.general.use_system_prompts = false;
    cfg.general.auto_update = false;
    cfg.terminal.shell = .{ .program = .{ .program = file } };
    var text = try ui.FakeText.init(t.allocator);
    defer text.deinit();
    var window: ui.platform.Window = undefined;
    var pane: @import("autocode_shell").TerminalPane = .{};
    var chat = @import("autocode_shell").Conversation.init(t.allocator);
    defer chat.deinit();
    // No agent executable or language server is installed or configured in the fixture.
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    var app: Workbench = .{
        .allocator = t.allocator,
        .config = &cfg,
        .config_dir = dir,
        .window = &window,
        .log = .disabled,
        .io = t.io,
        .agent_home = parent,
        .agent = .{ .env = &env },
        .shell = .{ .locale = .en },
    };
    app.shell.showConversationWorkspace(&chat, &pane);
    try window.init(t.allocator, text.system(), ui.View.init(&app.shell, Shell.view), .{ .visible = false, .gpu = null });
    window.frame_hooks = .{ .ptr = &app, .before = Workbench.beforeFrame, .after = Workbench.afterFrame };
    defer window.deinit();
    defer app.deinit();

    locations.apply(&app, .file, file);
    try t.expectEqual(Security.Mode.restricted, app.shell.security.mode);
    const deadline = Io.Timestamp.now(t.io, .awake).addDuration(.fromSeconds(3));
    while (app.shell.workspace.preview == .loading) {
        if (Io.Timestamp.now(t.io, .awake).nanoseconds >= deadline.nanoseconds) return error.PreviewTimedOut;
        try t.io.sleep(.fromMilliseconds(5), .awake);
        window.frame();
    }
    try t.expect(app.shell.workspace.preview == .lines);
    try t.expectEqualStrings("const fixture = true;", app.shell.workspace.preview.lines[0]);
    // Even with a launch environment, a restricted workspace must not prepare a debug session.
    {
        app.language.runtime = .{ .env = &env, .config = dir, .exe = dir };
        defer app.language.runtime = null;
        app.shell.debugger.open = true;
        app.shell.debugger.request = .prepare;
        app.debugger.afterFrame(&app);
        try t.expectEqual(.restricted, app.shell.debugger.launcher.notice.?);
        try t.expect(app.shell.debugger.request == null);
        try t.expect(app.debugger.active == null);
        for (app.debugger.slots) |slot| try t.expect(slot == null);
        app.shell.debugger.open = false;
        app.shell.debugger.setup = false;
        app.shell.debugger.launcher.notice = null;
    }
    const index = try chat.newSession(.omp);
    try chat.sessionAtMut(index).draft.setText("This must not launch an engine.");
    chat.intent = .{ .send = index };
    chat.model_refresh = true;
    pane.status = .starting;
    app.shell.terminal_tabs.action = .new;
    app.shell.workspace.lsp.intent = .approve;
    window.frame();
    try t.expect(!chat.model_refresh and app.agent.catalog_worker == null);
    try t.expectEqual(.restricted_workspace, chat.agent_availability);
    try t.expect(chat.intent == null and chat.running == null and app.agent.worker == null);
    try t.expectEqualStrings("This must not launch an engine.", chat.sessionAtMut(index).draft.text());
    try t.expect(pane.status == .restricted and app.shell.terminal_tabs.len == 0 and app.terminals.buffer == null);
    try t.expect(app.shell.workspace.edit_read_only);
    try t.expect(app.language.session == null and app.language.preparation == null and app.shell.workspace.lsp.intent == null);

    try click(&window, "Trust Project…");
    window.frame();
    window.ctx.input.pushKey(.{ .key = .escape });
    window.frame();
    try t.expectEqual(Security.Mode.restricted, app.shell.security.mode);
    try t.expect(app.shell.security.prompt.kind == null);
    window.frame();
    try click(&window, "Trust Project…");
    window.frame();
    try click(&window, "Trust Project");
    try t.expectEqual(Security.Mode.trusted, app.shell.security.mode);
    try t.expectEqual(Decision.trusted, (try lookup(t.allocator, t.io, dir, app.workspace_trust.root.?, app.workspace_trust.inode)).?);

    trust.requestLocation(&app, .folder, child);
    window.frame();
    window.ctx.input.pushKey(.{ .key = .escape });
    window.frame();
    try t.expect(trust.takeLocation(&app) == null);
    try t.expectEqualStrings(parent, app.workspace_path.?);
    trust.requestLocation(&app, .folder, child);
    window.frame();
    try click(&window, "Replace Project");
    window.frame();
    try t.expectEqualStrings(child, app.workspace_path.?);
    try t.expectEqual(Security.Mode.restricted, app.shell.security.mode);

    // A folder needs neither files nor a Git repository to be an agent workspace.
    app.shell.revealConversation(&window.ctx);
    window.frame();
    var shows_restriction = false;
    for (window.ctx.nodes.items) |node| {
        const label = node.name orelse continue;
        if (std.mem.eql(u8, label, "Project is restricted. Select Trust Project… in the status bar.")) shows_restriction = true;
        try t.expect(!std.mem.eql(u8, label, "Open a project before running an agent."));
    }
    try t.expect(shows_restriction);
    try click(&window, "Trust Project…");
    window.frame();
    try click(&window, "Trust Project");
    window.frame();
    try t.expectEqual(Security.Mode.trusted, app.shell.security.mode);
    try t.expectEqual(.ready, chat.agent_availability);
    try t.expect(chat.running == null); // Trusting alone does not submit the draft.
    try t.expectEqualStrings("This must not launch an engine.", chat.sessionAt(index).draft.text());
    try click(&window, "Send to agent");
    try t.expectEqualStrings("This must not launch an engine.", chat.sessionAt(index).transcript.lastPrompt());
    try t.expectEqualStrings("", chat.sessionAt(index).draft.text());

    locations.apply(&app, .folder, parent);
    try t.expectEqual(Security.Mode.trusted, app.shell.security.mode);
    window.frame();
    try click(&window, "Revoke Trust…");
    window.frame();
    try click(&window, "Revoke Trust");
    try t.expectEqual(Security.Mode.restricted, app.shell.security.mode);
    try t.expectEqual(Decision.restricted, (try lookup(t.allocator, t.io, dir, app.workspace_trust.root.?, app.workspace_trust.inode)).?);
    try save(t.allocator, t.io, dir, .{ .path = app.workspace_trust.root.?, .inode = app.workspace_trust.inode, .decision = .trusted });
    app.workspace_trust.refresh_at = null;
    refresh(&app);
    try t.expectEqual(Security.Mode.trusted, app.shell.security.mode);
    try save(t.allocator, t.io, dir, .{ .path = app.workspace_trust.root.?, .inode = app.workspace_trust.inode, .decision = .restricted });
    app.workspace_trust.refresh_at = null;
    refresh(&app);
    try t.expectEqual(Security.Mode.restricted, app.shell.security.mode);

    // A live close uses the same app route; cancel never leaves an affirmative token.
    trust.requestWindowClose(&app);
    window.frame();
    window.ctx.input.pushKey(.{ .key = .escape });
    window.frame();
    try t.expect(!trust.takeWindowClose(&app));
    try t.expectEqualStrings(parent, app.workspace_path.?);
    trust.requestWindowClose(&app);
    try t.expectEqual(Prompt.Kind.close_window, app.shell.security.prompt.kind.?);
    try t.expect(app.shell.security.prompt.open and !app.shell.security.prompt.native);
    app.shell.security.prompt.cancel();
    try t.expect(handle(&app));

    cfg.general.use_system_prompts = true;
    trust.requestBlanket(&app);
    try t.expect(app.shell.security.prompt.native and !app.shell.security.prompt.open);
    app.shell.security.prompt.cancel(); // Do not display a system dialog in a hidden test window.
    try t.expect(handle(&app) and !takeBlanket(&app));
}
