//! Applies terminal intents between frames and resolves user-scoped launch preferences.
const std = @import("std");
const base = @import("zigui_base");
const Workbench = @import("workbench.zig").Workbench;
const Terminal = @import("platform/windows/terminal.zig").Terminal;
const vt = @import("autocode_terminal_contract");

/// Consumes pending UI intents without restarting an existing session on hide/show.
pub fn applyIntents(self: *Workbench) void {
    const pane = self.shell.terminal orelse return;
    if (pane.status == .starting) {
        pane.shell_name = "cmd.exe";
        if (self.terminal) |terminal| terminal.deinit();
        self.terminal = null;
        pane.screen = .{};
        pane.send_failed = false;
        self.terminal = start(self) catch {
            pane.status = .failed;
            self.log.err("app.terminal.start_failed", .{ .code = base.Code.unavailable });
            self.window.waker().wake();
            return;
        };
        pane.shell_name = self.terminal.?.shell_name;
        pane.status = .running;
        self.window.waker().wake();
    }
    defer pane.request_count = 0;
    defer pane.scroll = 0;
    const terminal = self.terminal orelse return;
    if (self.shell.bottom.open and pane.status == .running) terminal.resize(pane.size);
    if (pane.scroll != 0) terminal.scroll(pane.scroll);
    if (pane.request_count == 0) return;
    pane.send_failed = false;
    for (pane.requests[0..pane.request_count]) |request| {
        const input: vt.Input = switch (request) {
            .send => |value| value,
            .paste => blk: {
                if (self.terminal_fixture) continue;
                const clipboard = self.window.ctx.clipboard orelse continue;
                const text = clipboard.read(self.window.ctx.alloc()) orelse continue;
                break :blk .{ .paste = text };
            },
        };
        terminal.send(input) catch {
            pane.send_failed = true;
            break;
        };
    }
    self.window.waker().wake();
}

fn start(self: *Workbench) !*Terminal {
    if (self.terminal_buffer == null)
        self.terminal_buffer = try self.allocator.alloc(vt.Cell, vt.max_cells);
    var scratch: std.heap.ArenaAllocator = .init(self.allocator);
    defer scratch.deinit();
    const prefs = self.config.terminal;
    const cwd = try workingDirectory(
        scratch.allocator(),
        self.io,
        if (self.terminal_fixture) .always_home else prefs.working_directory,
        self.workspace_path,
        self.selected,
        self.agent_home,
    );
    return Terminal.start(self.allocator, self.io, .{
        .cwd = cwd,
        .size = self.shell.terminal.?.size,
        .workspace_root = self.workspace_path,
        .shell = if (self.terminal_fixture) .{ .program = .{ .program = "cmd" } } else prefs.shell,
        .env = if (self.terminal_fixture) &.{} else prefs.env,
        .base_env = self.terminal_env,
    }, self.window.waker());
}

const Directory = @import("autocode_settings").Terminal.Directory;

fn workingDirectory(
    a: std.mem.Allocator,
    io: std.Io,
    mode: Directory,
    project: ?[]const u8,
    selected: ?[]const u8,
    home: ?[]const u8,
) !?[]const u8 {
    const path = std.Io.Dir.path;
    const cwd = switch (mode) {
        .current_project_directory, .first_project_directory => project,
        .current_file_directory => if (project != null and selected != null)
            if (path.dirname(selected.?)) |parent| try path.join(a, &.{ project.?, parent }) else project
        else
            project,
        .always_home => return home,
        .always => |raw| if (std.mem.eql(u8, raw, "~"))
            return home
        else if (std.mem.startsWith(u8, raw, "~/") or std.mem.startsWith(u8, raw, "~\\"))
            try path.join(a, &.{ home orelse return null, raw[2..] })
        else if (path.isAbsolute(raw))
            raw
        else
            return home,
    } orelse return home;
    if (exists(io, cwd)) return cwd;
    if (mode == .current_file_directory) if (project) |root| {
        if (exists(io, root)) return root;
    };
    return home;
}

fn exists(io: std.Io, dir: []const u8) bool {
    const handle = std.Io.Dir.openDirAbsolute(io, dir, .{}) catch return false;
    handle.close(io);
    return true;
}

test "terminal directory resolves the file parent and falls back for invalid paths" {
    const t = std.testing;
    var dir = t.tmpDir(.{});
    defer dir.cleanup();
    try dir.dir.createDir(t.io, "src", .default_dir);
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try dir.dir.realPathFileAlloc(t.io, ".", a);
    const src = try std.Io.Dir.path.join(a, &.{ root, "src" });
    try t.expectEqualStrings(src, (try workingDirectory(a, t.io, .current_file_directory, root, "src/main.zig", null)).?);
    try t.expectEqualStrings(root, (try workingDirectory(a, t.io, .current_file_directory, root, "gone/main.zig", null)).?);
    try t.expectEqualStrings(src, (try workingDirectory(a, t.io, .{ .always = "~/src" }, null, null, root)).?);
    try t.expectEqualStrings(root, (try workingDirectory(a, t.io, .{ .always = "~/gone" }, null, null, root)).?);
}
