//! User-scoped trust, independent of executable/agent consent. Approval matches only the exact canonical root.
const std = @import("std");
const Workbench = @import("workbench.zig").Workbench;
const Shell = @import("autocode_shell").Shell;
const Security = @import("autocode_shell").WorkspaceSecurity;
const Prompt = Security.Prompt;
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;
const Inode = Io.File.INode;

const file_name = "workspace-trust.json";
const max_bytes = 1024 * 1024;
const Decision = enum { trusted, restricted };
const Record = struct { path: []const u8, inode: Inode, decision: Decision };
const Location = struct { kind: Shell.OpenKind, path: ?[]const u8 };

pub const State = struct {
    root: ?[]u8 = null,
    inode: Inode = 0,
    decision: ?Decision = null,
    read_failed: bool = false,
    local_revocation: bool = false,
    revision: ?Revision = null,
    refresh_at: ?Io.Timestamp = null,
    location: ?Location = null,
    location_ready: bool = false,
    blanket_ready: bool = false,
    window_close_ready: bool = false,
};

const Revision = struct { inode: Inode, size: u64, modified: Io.Timestamp };

fn revision(io: Io, dir: Dir) !?Revision {
    const stat = dir.statFile(io, file_name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    if (stat.kind != .file or stat.size > max_bytes) return error.InvalidTrustFile;
    return .{ .inode = stat.inode, .size = stat.size, .modified = stat.mtime };
}

fn records(a: Allocator, io: Io, dir: Dir) ![]const Record {
    const info = dir.statFile(io, file_name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    if (info.kind != .file or info.size > max_bytes) return error.InvalidTrustFile;
    const file = try dir.openFile(io, file_name, .{ .follow_symlinks = false, .allow_directory = false });
    defer file.close(io);
    if ((try file.stat(io)).kind != .file) return error.InvalidTrustFile;
    var buffer: [4096]u8 = undefined;
    var reader = file.reader(io, &buffer);
    const bytes = try reader.interface.allocRemaining(a, .limited(max_bytes));
    const loaded = try std.json.parseFromSliceLeaky([]const Record, a, bytes, .{});
    for (loaded) |record| {
        if (!std.unicode.utf8ValidateSlice(record.path) or std.mem.indexOfScalar(u8, record.path, 0) != null or
            !Dir.path.isAbsolute(record.path) or record.path.len > Dir.max_path_bytes) return error.InvalidTrustFile;
    }
    return loaded;
}

fn lookup(gpa: Allocator, io: Io, dir: Dir, root: []const u8, inode: Inode) !?Decision {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var exact: ?Decision = null;
    for (try records(arena.allocator(), io, dir)) |record| {
        if (record.decision == .restricted and samePath(record.path, root)) return .restricted;
        if (record.decision == .trusted and record.inode == inode and std.mem.eql(u8, record.path, root)) exact = .trusted;
        // A revocation covers automatic blanket trust below that root, not explicit child approvals.
        if (record.decision == .restricted and restrictedAncestor(record.path, root) and exact == null) exact = .restricted;
    }
    return exact;
}

fn samePath(a: []const u8, b: []const u8) bool {
    return if (@import("builtin").os.tag == .windows) std.os.windows.eqlIgnoreCaseWtf8(a, b) else std.mem.eql(u8, a, b);
}

fn restrictedAncestor(ancestor_path: []const u8, root: []const u8) bool {
    var parent = Dir.path.dirname(root);
    while (parent) |path| : (parent = Dir.path.dirname(path)) {
        if (samePath(ancestor_path, path)) return true;
    }
    return false;
}

fn save(gpa: Allocator, io: Io, dir: Dir, record: Record) !void {
    const lock = try dir.createFile(io, "workspace-trust.lock", .{
        .truncate = false,
        .lock = .exclusive,
        .lock_nonblocking = true,
        .resolve_beneath = true,
    });
    defer lock.close(io);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var next: std.ArrayList(Record) = .empty;
    for (try records(a, io, dir)) |existing| {
        if (!(std.mem.eql(u8, existing.path, record.path) or
            (existing.decision == .restricted and samePath(existing.path, record.path)))) try next.append(a, existing);
    }
    try next.append(a, record);
    const bytes = try std.json.Stringify.valueAlloc(a, next.items, .{});
    if (bytes.len >= max_bytes) return error.TrustLimitReached;
    var atomic = try dir.createFileAtomic(io, file_name, .{ .replace = true });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, bytes);
    try atomic.file.sync(io);
    try atomic.replace(io);
}

fn mode(state: *const State, open: bool, blanket: bool) Security.Mode {
    if (!open) return .absent;
    if (state.root == null or state.read_failed) return .restricted;
    if (state.decision) |decision| return if (decision == .trusted) .trusted else .restricted;
    return if (blanket) .blanket else .restricted;
}

pub fn opened(app: *Workbench, dir: Dir) void {
    const state = &app.workspace_trust;
    var path: [Dir.max_path_bytes]u8 = undefined;
    const security = &app.shell.security;
    defer settingsChanged(app);
    const length = dir.realPath(app.io, &path) catch {
        security.save_failed = true;
        return;
    };
    const stat = dir.stat(app.io) catch {
        security.save_failed = true;
        return;
    };
    const canonical = path[0..length];
    if (!std.unicode.utf8ValidateSlice(canonical) or stat.kind != .directory) {
        security.save_failed = true;
        return;
    }
    state.root = app.allocator.dupe(u8, canonical) catch {
        security.save_failed = true;
        return;
    };
    state.inode = stat.inode;
    refresh(app);
}

/// A second window using the same user configuration must notice revocations too.
pub fn refresh(app: *Workbench) void {
    const state = &app.workspace_trust;
    const root = state.root orelse return;
    const config = app.config_dir orelse return;
    const now = Io.Timestamp.now(app.io, .awake);
    if (state.refresh_at) |deadline| if (now.nanoseconds < deadline.nanoseconds) return;
    const first = state.refresh_at == null;
    state.refresh_at = now.addDuration(.fromSeconds(1));
    const stamp = revision(app.io, config) catch {
        readFailed(app);
        return;
    };
    if (!first and std.meta.eql(stamp, state.revision)) return;
    const decision = lookup(app.allocator, app.io, config, root, state.inode) catch {
        readFailed(app);
        return;
    };
    state.revision = stamp;
    if (!state.local_revocation) state.decision = decision;
    if (!state.read_failed and !state.local_revocation) app.shell.security.save_failed = false;
    settingsChanged(app);
}

fn readFailed(app: *Workbench) void {
    app.workspace_trust.read_failed = true;
    app.shell.security.save_failed = true;
    settingsChanged(app);
}

pub fn settingsChanged(app: *Workbench) void {
    const security = &app.shell.security;
    const next = mode(&app.workspace_trust, app.workspace_path != null, app.config.general.trust_all_worktrees);
    if (next != security.mode and (next == .restricted or security.mode == .restricted)) stop(app);
    if (security.mode != next) {
        security.mode = next;
        @import("title_worktree_host.zig").updateTitle(app);
        app.window.waker().wake();
    }
}

pub fn closing(app: *Workbench) void {
    stop(app);
    const state = &app.workspace_trust;
    const security = &app.shell.security;
    if (security.prompt.kind != .blanket) security.prompt = .{};
    security.mode = .absent;
    security.requested = false;
    security.save_failed = false;
    state.window_close_ready = false;
    state.location_ready = false;
    if (state.root) |root| app.allocator.free(root);
    state.root = null;
    state.inode = 0;
    state.decision = null;
    state.read_failed = false;
    state.local_revocation = false;
    state.revision = null;
    state.refresh_at = null;
}

pub fn deinit(app: *Workbench) void {
    clearLocation(app);
}

fn stop(app: *Workbench) void {
    if (app.shell.conversation) |chat| {
        app.agent.cancelProject(chat);
        chat.projectChanged();
    }
    app.language.reset(&app.shell.workspace.lsp, app.allocator);
    app.shell.outline.unpin();
    app.definition_target = null;
    app.debugger.stop(app);
    app.embedded_tasks.stop(app);
    app.git_remote.stop(app);
    app.git_history_request.reset(app);
    @import("terminal_host.zig").stopProject(app);
}

pub fn executionAllowed(app: *const Workbench) bool {
    return app.workspace_path == null or switch (app.shell.security.mode) {
        .trusted, .blanket => true,
        .absent, .restricted => false,
    };
}

pub fn executionRoot(app: *const Workbench) ?[]const u8 {
    return if (executionAllowed(app)) app.workspace_trust.root else null;
}

/// Recheck the trust identity at process-launch boundaries, not during UI rendering.
pub fn validateExecutionRoot(app: *Workbench) bool {
    if (app.workspace_path == null) return true;
    if (!executionAllowed(app)) return false;
    validateIdentity(app) catch {
        app.workspace_trust.read_failed = true;
        app.shell.security.save_failed = true;
        settingsChanged(app);
        return false;
    };
    return true;
}

pub fn agentDirectory(app: *const Workbench) ?[]const u8 {
    return if (app.workspace_path != null) executionRoot(app) else app.agent_home;
}

fn change(app: *Workbench, decision: Decision) void {
    const state = &app.workspace_trust;
    const security = &app.shell.security;
    if (decision == .restricted) {
        // A failed write must never keep an active session running.
        state.local_revocation = true;
        state.decision = .restricted;
        settingsChanged(app);
    }
    persist(app, decision) catch {
        security.save_failed = true;
        return;
    };
    state.decision = decision;
    state.local_revocation = false;
    security.save_failed = false;
    settingsChanged(app);
}

fn persist(app: *Workbench, decision: Decision) !void {
    const state = &app.workspace_trust;
    const config = app.config_dir orelse return error.NoConfigDirectory;
    const root = state.root orelse return error.NoWorkspaceIdentity;
    if (decision == .trusted) try validateIdentity(app);
    try save(app.allocator, app.io, config, .{ .path = root, .inode = state.inode, .decision = decision });
    state.read_failed = false;
}

fn validateIdentity(app: *const Workbench) !void {
    const root = app.workspace_trust.root orelse return error.NoWorkspaceIdentity;
    const dir = try Dir.openDirAbsolute(app.io, root, .{ .follow_symlinks = false });
    defer dir.close(app.io);
    const stat = try dir.stat(app.io);
    var storage: [Dir.max_path_bytes]u8 = undefined;
    if (stat.kind != .directory or stat.inode != app.workspace_trust.inode or
        !std.mem.eql(u8, root, storage[0..try dir.realPath(app.io, &storage)])) return error.WorkspaceChanged;
}

fn clearLocation(app: *Workbench) void {
    const state = &app.workspace_trust;
    if (state.location) |location| if (location.path) |path| app.allocator.free(path);
    state.location = null;
    state.location_ready = false;
}

pub fn requestLocation(app: *Workbench, kind: Shell.OpenKind, picked: ?[]const u8) void {
    if (app.shell.security.prompt.kind != null or (picked == null and kind != .close_project)) return;
    const path = if (picked) |value| app.allocator.dupe(u8, value) catch {
        app.shell.open_failed = true;
        app.window.waker().wake();
        return;
    } else null;
    clearLocation(app);
    app.workspace_trust.location = .{ .kind = kind, .path = path };
    if (app.workspace_path == null) {
        app.workspace_trust.location_ready = true;
        app.window.waker().wake();
        return;
    }
    begin(app, if (kind == .close_project) .close_project else .replace_project, path orelse app.workspace_path.?);
}

pub fn takeLocation(app: *Workbench) ?Location {
    const state = &app.workspace_trust;
    if (!state.location_ready) return null;
    state.location_ready = false;
    return state.location;
}

pub fn requestBlanket(app: *Workbench) void {
    if (app.shell.security.prompt.kind != null or app.config.general.trust_all_worktrees) return;
    begin(app, .blanket, "");
}

pub fn takeBlanket(app: *Workbench) bool {
    const ready = app.workspace_trust.blanket_ready;
    app.workspace_trust.blanket_ready = false;
    return ready;
}

pub fn requestWindowClose(app: *Workbench) void {
    if (app.window.picking_path or app.shell.security.prompt.kind != null or app.workspace_trust.window_close_ready) return;
    if (app.workspace_path) |root| {
        clearLocation(app);
        begin(app, .close_window, root);
    } else begin(app, .close_agent_window, "");
}

pub fn takeWindowClose(app: *Workbench) bool {
    const ready = app.workspace_trust.window_close_ready;
    app.workspace_trust.window_close_ready = false;
    return ready;
}

fn begin(app: *Workbench, kind: Prompt.Kind, details: []const u8) void {
    const native = app.config.general.use_system_prompts;
    app.shell.security.prompt = .{ .kind = kind, .details = details, .open = !native, .native = native };
    if (kind == .blanket) if (app.settings_window) |owner| owner.waker().wake();
    app.window.waker().wake();
}

/// Run before consuming location and execution intents. A pending choice is never replayed.
pub fn handle(app: *Workbench) bool {
    const security = &app.shell.security;
    const requested = security.requested;
    security.requested = false;
    if (requested and security.prompt.kind == null) {
        if (app.workspace_trust.root) |root| {
            begin(app, if (security.mode == .restricted) .trust else .revoke, root);
        }
    }
    const prompt = &security.prompt;
    const kind = prompt.kind orelse return false;
    if (prompt.open) return true;
    const owner = if (kind == .blanket) app.settings_window orelse app.window else app.window;
    const result = if (prompt.result) |choice|
        choice
    else if (prompt.native)
        nativeConfirm(app, owner, Prompt.copy(kind, app.shell.locale), prompt.details)
    else
        .cancel;
    prompt.* = .{};
    if (result == .confirm and !app.window.closed and !owner.closed) {
        switch (kind) {
            .trust => change(app, .trusted),
            .revoke => change(app, .restricted),
            .blanket => app.workspace_trust.blanket_ready = true,
            .close_project, .replace_project => app.workspace_trust.location_ready = true,
            .close_window, .close_agent_window => app.workspace_trust.window_close_ready = true,
        }
    } else if (kind == .close_project or kind == .replace_project) clearLocation(app);
    if (kind == .blanket and !owner.closed) owner.waker().wake();
    if (!app.window.closed) app.window.waker().wake();
    return true;
}

extern "user32" fn MessageBoxW(*anyopaque, [*:0]const u16, [*:0]const u16, u32) callconv(.winapi) i32;
extern "user32" fn ReleaseCapture() callconv(.winapi) i32;

fn nativeConfirm(app: *Workbench, owner: *@import("zigui_ui").platform.Window, labels: Prompt.Copy, details: []const u8) Prompt.Decision {
    if (owner.closed or owner.picking_path or app.window.picking_path) return .cancel;
    const a = app.allocator;
    const message = std.fmt.allocPrint(a, "{s}\n\n{s}", .{ labels.message, details }) catch return .cancel;
    defer a.free(message);
    const text = std.unicode.utf8ToUtf16LeAllocZ(a, message) catch return .cancel;
    defer a.free(text);
    const caption = std.unicode.utf8ToUtf16LeAllocZ(a, labels.title) catch return .cancel;
    defer a.free(caption);
    // The nested loop may render either window, but must not consume its intents.
    app.window.picking_path = true;
    owner.picking_path = true;
    defer {
        owner.picking_path = false;
        app.window.picking_path = false;
    }
    _ = ReleaseCapture();
    const flags = 0x0001 | 0x0030 | 0x0100; // MB_OKCANCEL | MB_ICONWARNING | MB_DEFBUTTON2
    return if (MessageBoxW(@ptrCast(owner.hwnd), text, caption, flags) == 1) .confirm else .cancel;
}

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
    const click = @import("startup_smoke.zig").clickWindow;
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
    const index = try chat.newSession(.omp);
    try chat.sessionAtMut(index).draft.setText("This must not launch an engine.");
    chat.intent = .{ .send = index };
    chat.model_refresh = true;
    pane.status = .starting;
    app.shell.terminal_tabs.action = .new;
    app.shell.workspace.lsp.intent = .approve;
    window.frame();
    try t.expect(!chat.model_refresh and app.agent.catalog_worker == null);
    try t.expect(!chat.agent_available and chat.intent == null and chat.running == null and app.agent.worker == null);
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

    requestLocation(&app, .folder, child);
    window.frame();
    window.ctx.input.pushKey(.{ .key = .escape });
    window.frame();
    try t.expect(takeLocation(&app) == null);
    try t.expectEqualStrings(parent, app.workspace_path.?);
    requestLocation(&app, .folder, child);
    window.frame();
    try click(&window, "Replace Project");
    window.frame();
    try t.expectEqualStrings(child, app.workspace_path.?);
    try t.expectEqual(Security.Mode.restricted, app.shell.security.mode);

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
    requestWindowClose(&app);
    window.frame();
    window.ctx.input.pushKey(.{ .key = .escape });
    window.frame();
    try t.expect(!takeWindowClose(&app));
    try t.expectEqualStrings(parent, app.workspace_path.?);
    requestWindowClose(&app);
    try t.expectEqual(Prompt.Kind.close_window, app.shell.security.prompt.kind.?);
    try t.expect(app.shell.security.prompt.open and !app.shell.security.prompt.native);
    app.shell.security.prompt.cancel();
    try t.expect(handle(&app));

    cfg.general.use_system_prompts = true;
    requestBlanket(&app);
    try t.expect(app.shell.security.prompt.native and !app.shell.security.prompt.open);
    app.shell.security.prompt.cancel(); // Do not display a system dialog in a hidden test window.
    try t.expect(handle(&app) and !takeBlanket(&app));
}
