//! Applies terminal intents between frames and resolves user-scoped launch preferences.
const std = @import("std");
const base = @import("zigui_base");
const Workbench = @import("workbench.zig").Workbench;
const Terminal = @import("platform/windows/terminal.zig").Terminal;
const vt = @import("autocode_terminal_contract");
const native = @import("platform/windows/terminal_win32.zig");
const links = @import("platform/windows/links.zig");
const trust = @import("workspace_trust.zig");

/// Coalesce output bells in one snapshot. Disabled bells are never replayed.
pub fn updateBell(self: *const Workbench, before: vt.Screen, after: vt.Screen) void {
    if (!self.terminal_fixture and self.config.terminal.bell == .system and
        before.bell_count != after.bell_count)
        native.systemBell();
}

fn safeLink(url: []const u8) bool {
    for (url) |byte| if (byte <= ' ' or byte >= 0x7f or byte == '\\' or byte == '"') return false;
    const uri = std.Uri.parse(url) catch return false;
    const host = (uri.host orelse return false).percent_encoded;
    if (uri.user != null or uri.port == 0 or
        (!std.ascii.eqlIgnoreCase(uri.scheme, "https") and !std.ascii.eqlIgnoreCase(uri.scheme, "http"))) return false;
    const authority_end = std.mem.findAnyPos(u8, url, uri.scheme.len + 3, "/?#") orelse url.len;
    const suffix = url[uri.scheme.len + 3 + host.len .. authority_end];
    if (suffix.len != 0) {
        if (suffix[0] != ':' or uri.port == null) return false;
        for (suffix[1..]) |byte| if (!std.ascii.isDigit(byte)) return false;
    }
    if (host[0] == '[') {
        _ = std.Io.net.Ip6Address.parse(host[1 .. host.len - 1], 0) catch return false;
    } else {
        std.Io.net.HostName.validate(host) catch return false;
    }
    return true;
}

test "terminal only accepts explicit web URLs for opening" {
    const t = std.testing;
    for ([_][]const u8{ "https://example.org/index?q=a%20b#part", "HTTP://localhost:8080/", "http://[::1]:8080/" }) |url|
        try t.expect(safeLink(url));
    for ([_][]const u8{
        "",                         "example.org",                      "//example.org",                  "file://example.org/share", "javascript:alert(1)",     "ms-settings:windowsupdate",
        "https:example.org",        "https:///example.org",             "https://example.org@evil.test/", "https://%2f%2fhost.test",  "https://[::1]extra/",     "https://example.org:+80/",
        "https://example.org:8_0/", "https://example.org/\x00file.exe", "https://example.org/\r\n",       "https://example.org\\x",   "https://example.org/\"x",
    }) |url| try t.expect(!safeLink(url));
}

/// Forgets both the process and queued input so another project cannot inherit either.
pub fn stopProject(self: *Workbench) void {
    const pane = self.shell.terminal orelse return;
    if (self.terminal) |terminal| terminal.deinit();
    self.terminal = null;
    pane.status = if (self.shell.terminal_open) .exited else .idle;
    pane.screen = .{};
    pane.shell_name = "cmd.exe";
    pane.request_count = 0;
    pane.link = null;
    pane.scroll = 0;
    pane.send_failed = false;
    pane.resetInteraction();
}

/// Consumes pending UI intents without restarting an existing session on hide/show.
pub fn applyIntents(self: *Workbench) void {
    const pane = self.shell.terminal orelse return;
    defer pane.link = null;
    defer pane.request_count = 0;
    defer pane.scroll = 0;
    if (!trust.executionAllowed(self)) {
        if (self.terminal != null) stopProject(self);
        if (pane.status != .restricted) {
            pane.status = .restricted;
            self.window.waker().wake();
        }
        return;
    }
    if (pane.status == .restricted) {
        pane.status = if (self.shell.terminal_open) .exited else .idle;
        self.window.waker().wake();
    }
    if (pane.status == .starting) {
        pane.shell_name = "cmd.exe";
        if (self.terminal) |terminal| terminal.deinit();
        self.terminal = null;
        pane.screen = .{};
        pane.send_failed = false;
        pane.resetInteraction();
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
    const terminal = self.terminal orelse return;
    // Only the pane's explicit link gesture queues a URL; screen output cannot open one.
    if (!self.terminal_fixture) if (pane.link) |url| {
        if (safeLink(url)) links.open(self.allocator, url) catch {
            self.log.warn("app.terminal.open_link_failed", .{});
        };
    };
    terminal.setPrefs(self.config.terminal);
    // The pane only measures during layout; resize ignores an unchanged size.
    if (pane.status == .running) terminal.resize(pane.size);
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
    if (!trust.validateExecutionRoot(self)) return error.RestrictedWorkspace;
    const root = trust.executionRoot(self);
    if (self.workspace_path != null and root == null) return error.RestrictedWorkspace;
    if (self.terminal_buffer == null)
        self.terminal_buffer = try self.allocator.alloc(vt.Cell, vt.max_cells);
    var scratch: std.heap.ArenaAllocator = .init(self.allocator);
    defer scratch.deinit();
    const prefs = self.config.terminal;
    const cwd = try workingDirectory(
        scratch.allocator(),
        self.io,
        if (self.terminal_fixture) .always_home else prefs.working_directory,
        root,
        self.selected,
        self.agent_home,
    );
    const venv = if (self.terminal_fixture) null else try detectVenv(scratch.allocator(), self.io, cwd, prefs.detect_venv);
    return Terminal.start(self.allocator, self.io, .{
        .cwd = cwd,
        .size = self.shell.terminal.?.size,
        .workspace_root = root,
        .shell = if (self.terminal_fixture) .{ .program = .{ .program = "cmd" } } else prefs.shell,
        .env = if (self.terminal_fixture) &.{} else prefs.env,
        .base_env = self.terminal_env,
        .prefs = prefs,
        .venv = venv,
    }, self.window.waker());
}

/// Only inspect metadata; the child starts the resolved shell, not an activation script.
fn detectVenv(a: std.mem.Allocator, io: std.Io, cwd: ?[]const u8, directories: ?[]const []const u8) !?[]const u8 {
    const candidates = directories orelse return null;
    const root = cwd orelse return null;
    // A semicolon cannot be represented as part of a Windows PATH entry.
    if (!std.fs.path.isAbsoluteWindows(root) or std.mem.findAny(u8, root, "\x00;\"") != null) return null;
    const dir = std.Io.Dir.openDirAbsolute(io, root, .{}) catch return null;
    defer dir.close(io);
    for (candidates) |name| {
        if (std.mem.findAny(u8, name, "\x00:;\"") != null) continue;
        var parts = std.mem.splitAny(u8, name, "/\\");
        while (parts.next()) |part| {
            // Reject rooted paths, traversal, and Win32 trailing-dot/space aliases.
            if (part.len == 0 or part[part.len - 1] == '.' or part[part.len - 1] == ' ') break;
        } else {
            const candidate = dir.openDir(io, name, .{}) catch continue;
            defer candidate.close(io);
            const config = candidate.statFile(io, "pyvenv.cfg", .{}) catch continue;
            if (config.kind != .file) continue;
            const python = candidate.statFile(io, "Scripts\\python.exe", .{}) catch continue;
            if (python.kind != .file) continue;
            return try std.fs.path.join(a, &.{ root, name });
        }
    }
    return null;
}

const Directory = @import("autocode_settings_contract").Terminal.Directory;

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

test "terminal detects a Windows venv in the resolved directory without running it" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "src/.env/Scripts/python.exe");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "src/.env/pyvenv.cfg", .data = "home = C:\\Python\n" });
    try tmp.dir.createDirPath(t.io, "src/env/Scripts");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "src/env/Scripts/python.exe", .data = "not executable" });
    try tmp.dir.createDirPath(t.io, "src/.venv/Scripts");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "src/.venv/pyvenv.cfg", .data = "home = C:\\Python\n" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "src/.venv/Scripts/python.exe", .data = "not executable" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "src/.venv/Scripts/activate.bat", .data = "@exit /b 1\r\n" });

    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const cwd = try workingDirectory(a, t.io, .current_file_directory, root, "src/main.py", null);
    const expected = try std.fs.path.join(a, &.{ cwd.?, ".venv" });
    const defaults = @import("autocode_settings_contract").Terminal.venv_directories;
    try t.expectEqualStrings(expected, (try detectVenv(a, t.io, cwd, defaults)).?);
    try t.expectEqualStrings(expected, (try detectVenv(a, t.io, root, &.{"src\\.venv"})).?);
    try t.expectEqual(@as(?[]const u8, null), try detectVenv(a, t.io, cwd, null));
    try t.expectEqual(@as(?[]const u8, null), try detectVenv(a, t.io, cwd, &.{}));
    try t.expectEqual(@as(?[]const u8, null), try detectVenv(a, t.io, cwd, &.{ ".env", "env" }));
    try t.expectEqual(@as(?[]const u8, null), try detectVenv(a, t.io, cwd, &.{ "..\\src\\.venv", expected }));
    try t.expectEqual(@as(?[]const u8, null), try detectVenv(a, t.io, root, defaults));
}
