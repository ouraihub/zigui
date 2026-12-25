//! Publishes launcher rows; no execution happens here.
const std = @import("std");
const workspace_scan = @import("../workspace/workspace_scan_host.zig");
const Task = @import("autocode_debugger_trace").session.Task;
const App = @import("../../workbench.zig").Workbench;
const View = @import("autocode_shell").Debugger;
const trust = @import("../workspace/workspace_trust.zig");
const privacy = @import("../workspace/workspace_private.zig");
const files = @import("autocode_project").editor_file;
const catalog = @import("catalog.zig");
const processes = @import("../../platform/windows/debugger/processes.zig");
const Launcher = @FieldType(View, "launcher");
const Mode = @FieldType(Launcher, "mode");
const Row = std.meta.Elem(@FieldType(Launcher, "rows"));

const path_picker = @import("paths.zig");

pub const Policy = struct {
    app: *const App,

    pub fn permits(self: Policy, path: []const u8) bool {
        var end = path.len;
        while (end > 0) {
            if (privacy.private(self.app.config.general, path[0..end])) return false;
            end = std.mem.lastIndexOfScalar(u8, path[0..end], '/') orelse 0;
        }
        return true;
    }
};

pub const State = struct {
    mode: ?Mode = null,
    entries: ?catalog.Catalog = null,
    running: ?[]processes.Entry = null,
    rows: ?std.heap.ArenaAllocator = null,

    pub fn clear(self: *State, app: *App) void {
        const launcher = &app.shell.debugger.launcher;
        launcher.clearProfile();
        launcher.rows = &.{};
        launcher.server_tasks = &.{};
        launcher.server_task = null;
        launcher.failed = false;
        launcher.has_history = false;
        if (self.rows) |*a| a.deinit();
        if (self.entries) |*entries| entries.deinit();
        if (self.running) |running| processes.freeList(app.allocator, running);
        self.* = .{};
    }

    pub fn sync(self: *State, app: *App, history: ?[]const u8) void {
        const view = &app.shell.debugger;
        const launcher = &view.launcher;
        if (!view.setup or !launcher.allowed) {
            if (self.mode != null) self.clear(app);
            return;
        }
        if (self.mode == launcher.mode) return;
        self.clear(app);
        self.mode = launcher.mode;
        self.populate(app, history) catch {
            launcher.failed = true;
        };
        app.window.waker().wake();
    }

    pub fn selectedServer(self: *const State, app: *const App) !?Task {
        const index = app.shell.debugger.launcher.server_task orelse return null;
        if (self.mode != .launch) return error.InvalidInput;
        const entries = self.entries orelse return error.InvalidInput;
        if (index >= entries.tasks.len) return error.InvalidInput;
        const task = entries.tasks[index];
        const policy: Policy = .{ .app = app };
        if (!policy.permits(catalog.tasks_path) or !policy.permits(task.cwd orelse "")) return error.Restricted;
        return task;
    }

    pub fn namedServer(self: *const State, label: []const u8) !Task {
        const entries = self.entries orelse return error.ProfileServerMissing;
        if (entries.tasks_error != null) return error.ProfileServerMissing;
        var match: ?Task = null;
        for (entries.tasks) |task| {
            if (!std.mem.eql(u8, task.label, label)) continue;
            if (match != null) return error.ProfileServerMissing;
            match = task;
        }
        return match orelse error.ProfileServerMissing;
    }

    fn populate(self: *State, app: *App, history: ?[]const u8) !void {
        const launcher = &app.shell.debugger.launcher;
        const root = trust.executionRoot(app) orelse return;
        if (!trust.validateExecutionRoot(app)) return;
        self.rows = .init(app.allocator);
        const a = self.rows.?.allocator();
        const policy: Policy = .{ .app = app };
        var rows: std.ArrayList(Row) = .empty;
        switch (launcher.mode) {
            .debug, .run => {
                self.entries = try catalog.load(app.allocator, app.io, root, policy);
                const entries = &self.entries.?;
                if (launcher.mode == .debug) {
                    if (history) |title| {
                        try rows.append(a, .{ .title = try a.dupe(u8, title), .detail = if (app.shell.locale == .zh_cn) "最近调试" else "Recent debug session" });
                        launcher.has_history = true;
                    }
                    launcher.failed = entries.debug_error != null;
                    for (entries.scenarios, 0..) |scenario, i| try rows.append(a, .{
                        .title = scenario.label,
                        .detail = catalog.debug_path,
                        .index = i,
                        .browser_profile = scenario.browser != null,
                    });
                } else {
                    launcher.failed = entries.tasks_error != null;
                    for (entries.tasks) |task| try rows.append(a, .{ .title = task.label, .detail = catalog.tasks_path });
                }
            },
            .attach => {
                self.running = try processes.list(app.allocator);
                for (self.running.?, 0..) |entry, i| {
                    const relative = workspaceRelative(a, root, entry.path) catch |err| switch (err) {
                        error.RestrictedPath => continue,
                        else => return err,
                    };
                    if (relative) |path| if (!policy.permits(path)) continue;
                    const name = std.Io.Dir.path.basename(entry.path);
                    try rows.append(a, .{
                        .title = try a.print("{s} {d}", .{ name, entry.pid }),
                        .detail = relative orelse entry.path,
                        .command_line = if (relative != null and !app.config.general.redact_private_values) try commandPreview(a, entry, name) else null,
                        .index = i,
                    });
                }
                std.mem.sort(Row, rows.items, {}, attachLessThan);
            },
            .launch => {
                self.entries = try catalog.load(app.allocator, app.io, root, policy);
                const entries = &self.entries.?;
                launcher.failed = entries.tasks_error != null;
                const labels = try a.alloc([]const u8, entries.tasks.len);
                for (labels, entries.tasks) |*label, task| label.* = task.label;
                launcher.server_tasks = labels;
            },
        }
        launcher.rows = rows.items;
    }
};

/// Outside images have no workspace-relative path. Reject invalid paths inside the workspace.
pub fn workspaceRelative(a: std.mem.Allocator, root: []const u8, path: []const u8) !?[]const u8 {
    const uri = @import("../../lsp/protocol/uri.zig");
    const base = uri.localPath(root) orelse return error.RestrictedPath;
    if (!@import("../../platform/windows/build/files.zig").within(base, path)) return null;
    const copy = try a.dupe(u8, path);
    errdefer a.free(copy);
    const relative = path_picker.workspaceRelative(root, copy) orelse return error.RestrictedPath;
    if (!files.validRelative(relative)) return error.RestrictedPath;
    return relative;
}

fn commandPreview(a: std.mem.Allocator, entry: processes.Entry, name: []const u8) !?[]const u8 {
    const command = try processes.commandLine(a, entry) orelse return null;
    defer a.free(command);
    // Show the executable name instead of using the whole row for its absolute path.
    const line = std.mem.trimStart(u8, command, " ");
    const end = if (line.len != 0 and line[0] == '"')
        1 + (std.mem.indexOfScalar(u8, line[1..], '"') orelse return null) + 1
    else
        std.mem.indexOfScalar(u8, line, ' ') orelse line.len;
    const args = std.mem.trim(u8, line[end..], " ");
    if (args.len == 0) return null;
    return try a.print("{s} {s}", .{ name, args });
}

fn attachLessThan(_: void, left: Row, right: Row) bool {
    return std.ascii.lessThanIgnoreCase(left.title, right.title);
}

pub fn ensureConfigDirectory(app: *App, root: []const u8, policy: Policy) !void {
    files.applyTree(app.allocator, app.io, root, app.workspace_trust.inode, .create, .directory, "", ".autocode", policy) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
}

pub fn editConfig(app: *App, debug: bool) !void {
    if (!trust.validateExecutionRoot(app)) return error.Restricted;
    const root = trust.executionRoot(app) orelse return error.Restricted;
    const path = if (debug) catalog.debug_path else catalog.tasks_path;
    const policy: Policy = .{ .app = app };
    if (!policy.permits(path)) return error.Restricted;
    if (app.editor.find(path) == null) {
        if (files.read(app.allocator, app.io, root, path)) |existing| {
            app.allocator.free(existing.bytes);
        } else |err| switch (err) {
            error.FileNotFound => {
                try ensureConfigDirectory(app, root, policy);
                try files.saveCopy(app.io, root, path, if (debug)
                    "[\n  // {\"label\":\"Debug app\",\"adapter\":\"LLDB\",\"request\":\"launch\",\"program\":\"bin/app.exe\"}\n]\n"
                else
                    "[\n  // {\"label\":\"Build\",\"command\":\"zig\",\"args\":[\"build\"]}\n]\n");
                if (app.worker) |worker| workspace_scan.configure(app, worker);
            },
            else => return err,
        }
    }
    app.openPreview(path, null);
}
