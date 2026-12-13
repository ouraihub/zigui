//! User-scoped trust, independent of executable/agent consent. Approval matches only the exact canonical root.
const std = @import("std");
const Workbench = @import("../../workbench.zig").Workbench;
const Shell = @import("autocode_shell").Shell;
const Security = @import("autocode_shell").WorkspaceSecurity;
const Prompt = Security.Prompt;
const Io = std.Io;
const Dir = Io.Dir;
const Inode = Io.File.INode;
const store = @import("workspace_trust_store.zig");
const Decision = store.Decision;

const Location = struct { kind: Shell.OpenKind, path: ?[]const u8 };

pub const State = struct {
    root: ?[]u8 = null,
    inode: Inode = 0,
    decision: ?Decision = null,
    read_failed: bool = false,
    local_revocation: bool = false,
    revision: ?store.Revision = null,
    refresh_at: ?Io.Timestamp = null,
    location: ?Location = null,
    location_ready: bool = false,
    blanket_ready: bool = false,
    window_close_ready: bool = false,
};

pub fn mode(state: *const State, open: bool, blanket: bool) Security.Mode {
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
    const stamp = store.revision(app.io, config) catch {
        readFailed(app);
        return;
    };
    if (!first and std.meta.eql(stamp, state.revision)) return;
    const decision = store.lookup(app.allocator, app.io, config, root, state.inode) catch {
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
        @import("../git/title_worktree_host.zig").updateTitle(app);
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
    app.markdown_host.images.reset();
    app.markdown_host.target = null;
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
    @import("../terminal/terminal_host.zig").stopProject(app);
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
    try store.save(app.allocator, app.io, config, .{
        .path = root,
        .inode = state.inode,
        .decision = decision,
    });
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
