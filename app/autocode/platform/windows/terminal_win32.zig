//! ConPTY owns synchronous pipe ends. The parent reads output on a dedicated thread
//! and uses an overlapped input handle so shutdown can interrupt a stalled write.
const std = @import("std");
const Terminal = @import("terminal.zig").Terminal;
const contract = @import("autocode_terminal_contract");
const command_line = @import("zigui_proc").windows_command_line;
const Environ = std.process.Environ;
const w = std.os.windows;
const Handle = w.HANDLE;
const utf16 = std.unicode.utf8ToUtf16LeStringLiteral;

pub const Session = struct {
    console: Handle,
    job: Handle,
    process: Handle,
    input: Handle,
    output: Handle,
    write_event: Handle,
    /// Ownership transfers to Terminal; close only releases the native session.
    shell_name: []const u8,

    pub fn start(gpa: std.mem.Allocator, io: std.Io, options: Terminal.Options) !Session {
        const directory = if (options.cwd) |path| blk: {
            if (path.len == 0 or std.mem.findScalar(u8, path, 0) != null) return error.InvalidWorkingDirectory;
            break :blk try std.unicode.wtf8ToWtf16LeAllocZ(gpa, path);
        } else null;
        defer if (directory) |path| gpa.free(path);

        const exe = try resolveShell(gpa, io, options);
        defer gpa.free(exe);
        const exe_w = try std.unicode.wtf8ToWtf16LeAllocZ(gpa, exe);
        defer gpa.free(exe_w);
        const basename = std.fs.path.basenameWindows(exe);
        const args: []const []const u8 = switch (options.shell) {
            .system => &.{},
            .program => |program| program.args,
        };
        // Disable cmd AutoRun unless the user supplied exact arguments.
        const shell_args: []const []const u8 = if (args.len == 0 and std.ascii.eqlIgnoreCase(basename, "cmd.exe")) &.{"/d"} else args;
        const argv = try gpa.alloc([]const u8, 1 + shell_args.len);
        defer gpa.free(argv);
        argv[0] = exe;
        @memcpy(argv[1..], shell_args);
        const command = try command_line.encode(gpa, argv);
        defer gpa.free(command);
        const env = try childEnvironment(gpa, options);
        defer if (env) |block| {
            std.crypto.secureZero(u16, @constCast(block.slice));
            block.deinit(gpa);
        };
        const shell_name = try gpa.dupe(u8, basename);
        errdefer gpa.free(shell_name);

        const job = CreateJobObjectW(null, null) orelse return error.TerminalJobSetupFailed;
        errdefer w.CloseHandle(job);
        var limits = std.mem.zeroes(JobLimits);
        limits.basic.flags = 0x2000; // JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE, no breakaway.
        if (!SetInformationJobObject(job, 9, &limits, @sizeOf(JobLimits)).toBool())
            return error.TerminalJobSetupFailed;

        // Run after all pipe defers: on failure no output reader exists yet.
        var console: ?Handle = null;
        errdefer if (console) |handle| ClosePseudoConsole(handle);

        const input = try inputPipe(io);
        defer w.CloseHandle(input.console);
        errdefer w.CloseHandle(input.parent);
        const write_event = try event(true);
        errdefer w.CloseHandle(write_event);

        var output: Handle = undefined;
        var console_output: Handle = undefined;
        if (!CreatePipe(&output, &console_output, null, 0).toBool()) return error.TerminalPipeFailed;
        defer w.CloseHandle(console_output);
        errdefer w.CloseHandle(output);
        var hpc: Handle = undefined;
        if (CreatePseudoConsole(coord(options.size), input.console, console_output, 0, &hpc) < 0)
            return error.CreatePseudoConsoleFailed;
        console = hpc;

        var size: usize = 0;
        _ = InitializeProcThreadAttributeList(null, 2, 0, &size);
        if (size == 0 or w.GetLastError() != .INSUFFICIENT_BUFFER) return error.TerminalAttributeSetupFailed;
        const storage = try gpa.alignedAlloc(u8, .of(usize), size);
        defer gpa.free(storage);
        const attrs: *AttributeList = @ptrCast(storage.ptr);
        if (!InitializeProcThreadAttributeList(attrs, 2, 0, &size).toBool()) return error.TerminalAttributeSetupFailed;
        defer DeleteProcThreadAttributeList(attrs);
        // PSEUDOCONSOLE takes the handle itself (not a pointer to a handle).
        if (!UpdateProcThreadAttribute(attrs, 0, 0x00020016, hpc, @sizeOf(Handle), null, null).toBool())
            return error.TerminalAttributeSetupFailed;
        // JOB_LIST assigns membership atomically, before the shell can create another process.
        if (!UpdateProcThreadAttribute(attrs, 0, 0x0002000D, @ptrCast(&job), @sizeOf(Handle), null, null).toBool())
            return error.TerminalJobSetupFailed;

        var startup: StartupInfoEx = .{ .startup = std.mem.zeroes(w.STARTUPINFOW), .attributes = attrs };
        startup.startup.cb = @sizeOf(StartupInfoEx);
        // Leave the three handles null so ConPTY opens its own, even if ours are redirected.
        startup.startup.dwFlags = w.STARTF_USESTDHANDLES;
        var process: w.PROCESS.INFORMATION = undefined;
        if (!w.kernel32.CreateProcessW(
            exe_w.ptr,
            command.ptr,
            null,
            null,
            .FALSE,
            .{ .extended_startupinfo_present = true, .create_unicode_environment = env != null },
            if (env) |block| block.slice.ptr else null,
            if (directory) |path| path.ptr else null,
            &startup.startup,
            &process,
        ).toBool()) return switch (w.GetLastError()) {
            .DIRECTORY => error.InvalidWorkingDirectory,
            else => error.CreateTerminalShellFailed,
        };
        w.CloseHandle(process.hThread);
        return .{
            .console = hpc,
            .job = job,
            .process = process.hProcess,
            .input = input.parent,
            .output = output,
            .write_event = write_event,
            .shell_name = shell_name,
        };
    }

    /// Takes care of everything except `output`, which must already be closed or draining.
    pub fn close(self: Session) void {
        w.CloseHandle(self.job); // Also terminates detached descendants of the shell.
        // Avoid closing the pseudoconsole while the shell is still connecting during startup.
        _ = wait(&.{self.process}, 1000);
        w.CloseHandle(self.process);
        w.CloseHandle(self.input);
        w.CloseHandle(self.write_event);
        ClosePseudoConsole(self.console);
    }

    pub fn resize(self: Session, size: contract.Size) bool {
        return ResizePseudoConsole(self.console, coord(size)) >= 0;
    }

    pub fn write(self: Session, bytes: []const u8, stop: Handle, reader: Handle) bool {
        var remaining = bytes;
        while (remaining.len != 0) {
            if (!ResetEvent(self.write_event).toBool()) return false;
            var op: Overlapped = .{ .event = self.write_event };
            if (!WriteFile(self.input, remaining.ptr, @intCast(remaining.len), null, &op).toBool()) {
                if (w.GetLastError() != .IO_PENDING) return false;
                // Completion loses to cancellation, process exit, or a dead output pipe.
                if (wait(&.{ stop, self.process, reader, self.write_event }, infinite) != 3) {
                    _ = CancelIoEx(self.input, &op);
                    var ignored: u32 = undefined;
                    _ = GetOverlappedResult(self.input, &op, &ignored, .TRUE);
                    return false;
                }
            }
            var written: u32 = undefined;
            if (!GetOverlappedResult(self.input, &op, &written, .FALSE).toBool() or written == 0) return false;
            remaining = remaining[written..];
        }
        return true;
    }
};

fn coord(size: contract.Size) w.COORD {
    return .{ .X = @intCast(size.cols), .Y = @intCast(size.rows) };
}

fn childEnvironment(gpa: std.mem.Allocator, options: Terminal.Options) !?Environ.WindowsBlock {
    if (options.env.len == 0 and options.venv == null) {
        const base = options.base_env orelse return null;
        return try environmentBlock(gpa, base);
    }

    var env = if (options.base_env) |base|
        try base.clone(gpa)
    else
        try (Environ{ .block = .global }).createMap(gpa);
    defer env.deinit();
    var project_path = true;
    var project_virtual_env = true;
    var clear_python_home = true;
    for (options.env) |variable| {
        if (!Environ.Map.validateKeyForPut(variable.name) or variable.name[0] == '=')
            return error.InvalidEnvironmentVariable;
        try env.put(variable.name, variable.value);
        // Case-insensitive explicit overrides also win when set to an empty value.
        if (w.eqlIgnoreCaseWtf8(variable.name, "PATH")) project_path = false;
        if (w.eqlIgnoreCaseWtf8(variable.name, "VIRTUAL_ENV")) project_virtual_env = false;
        if (w.eqlIgnoreCaseWtf8(variable.name, "PYTHONHOME")) clear_python_home = false;
    }
    if (options.venv) |root| {
        if (project_virtual_env) try env.put("VIRTUAL_ENV", root);
        if (clear_python_home) _ = env.swapRemove("PYTHONHOME");
        if (project_path) {
            const path = env.get("PATH") orelse "";
            const projected = try std.mem.concat(gpa, u8, &.{ root, "\\Scripts", if (path.len == 0) "" else ";", path });
            errdefer gpa.free(projected);
            const key = try gpa.dupe(u8, "PATH");
            errdefer gpa.free(key);
            try env.putMove(key, projected);
        }
    }
    return try environmentBlock(gpa, &env);
}

pub fn systemBell() void {
    _ = MessageBeep(0); // MB_OK: the Windows system default sound.
}

fn environmentBlock(gpa: std.mem.Allocator, env: *const Environ.Map) !Environ.WindowsBlock {
    for (env.values()) |value| {
        if (std.mem.findScalar(u8, value, 0) != null) return error.InvalidEnvironmentVariable;
    }
    return env.createWindowsBlock(gpa, .{});
}

test "Windows venv affects only the child environment and explicit variables win" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "venv/Scripts");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "venv/pyvenv.cfg", .data = "home = C:\\Python\n" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "venv/Scripts/python.exe", .data = "not executable" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "venv/Scripts/zigui-venv-shell-test.exe", .data = "not executable" });
    const root = try tmp.dir.realPathFileAlloc(t.io, "venv", t.allocator);
    defer t.allocator.free(root);

    var base: Environ.Map = .init(t.allocator);
    defer base.deinit();
    try base.put("Path", "C:\\Tools");
    try base.put("PythonHome", "C:\\Python");
    try base.put("VIRTUAL_ENV", "C:\\old-venv");
    var options: Terminal.Options = .{ .base_env = &base, .venv = root };
    const projected = (try childEnvironment(t.allocator, options)).?;
    defer projected.deinit(t.allocator);
    var actual: Environ.Map = .init(t.allocator);
    defer actual.deinit();
    try actual.putWindowsBlock(projected.view());
    const expected_path = try std.mem.concat(t.allocator, u8, &.{ root, "\\Scripts;C:\\Tools" });
    defer t.allocator.free(expected_path);
    try t.expectEqualStrings(expected_path, actual.get("Path").?);
    try t.expectEqualStrings(root, actual.get("VIRTUAL_ENV").?);
    try t.expect(!actual.contains("PYTHONHOME"));
    try t.expectEqualStrings("C:\\Tools", base.get("PATH").?);
    try t.expectEqualStrings("C:\\old-venv", base.get("VIRTUAL_ENV").?);
    try t.expectEqualStrings("C:\\Python", base.get("PYTHONHOME").?);

    options.shell = .{ .program = .{ .program = "zigui-venv-shell-test" } };
    try t.expectError(error.ShellProgramNotFound, resolveShell(t.allocator, t.io, options));

    const unchanged = (try childEnvironment(t.allocator, .{ .base_env = &base })).?;
    defer unchanged.deinit(t.allocator);
    actual.clearRetainingCapacity();
    try actual.putWindowsBlock(unchanged.view());
    try t.expectEqualStrings("C:\\Tools", actual.get("PATH").?);
    try t.expectEqualStrings("C:\\old-venv", actual.get("VIRTUAL_ENV").?);
    try t.expectEqualStrings("C:\\Python", actual.get("PYTHONHOME").?);

    options.env = &.{
        .{ .name = "pAtH", .value = "" },
        .{ .name = "Virtual_Env", .value = "explicit venv" },
        .{ .name = "pythonhome", .value = "explicit home" },
    };
    const overridden = (try childEnvironment(t.allocator, options)).?;
    defer overridden.deinit(t.allocator);
    actual.clearRetainingCapacity();
    try actual.putWindowsBlock(overridden.view());
    try t.expectEqualStrings("", actual.get("PATH").?);
    try t.expectEqualStrings("explicit venv", actual.get("VIRTUAL_ENV").?);
    try t.expectEqualStrings("explicit home", actual.get("PYTHONHOME").?);
}

fn resolveShell(gpa: std.mem.Allocator, io: std.Io, options: Terminal.Options) ![]const u8 {
    switch (options.shell) {
        .system => {
            if (try installedPwsh(gpa)) |exe| return exe;
            if (try searchHostPath(gpa, io, options, "pwsh.exe")) |exe| return exe;
            const powershell = try systemPath(gpa, "\\WindowsPowerShell\\v1.0\\powershell.exe");
            errdefer gpa.free(powershell);
            if (try isExecutableFile(gpa, powershell)) return powershell;
            const cmd = try systemPath(gpa, "\\cmd.exe");
            gpa.free(powershell);
            return cmd;
        },
        .program => |program| {
            const exe = program.program;
            if (std.ascii.eqlIgnoreCase(exe, "cmd") or std.ascii.eqlIgnoreCase(exe, "cmd.exe"))
                return systemPath(gpa, "\\cmd.exe");
            if (std.ascii.eqlIgnoreCase(exe, "powershell") or std.ascii.eqlIgnoreCase(exe, "powershell.exe"))
                return systemPath(gpa, "\\WindowsPowerShell\\v1.0\\powershell.exe");
            if (std.ascii.eqlIgnoreCase(exe, "pwsh") or std.ascii.eqlIgnoreCase(exe, "pwsh.exe"))
                return (try installedPwsh(gpa)) orelse
                    (try searchHostPath(gpa, io, options, "pwsh.exe")) orelse
                    error.SystemShellNotFound;

            if (std.mem.findAny(u8, exe, "\x00\"") != null) return error.InvalidShellProgram;
            switch (std.fs.path.getWin32PathType(u8, exe)) {
                .drive_absolute, .unc_absolute => {
                    if (!std.ascii.eqlIgnoreCase(std.fs.path.extension(exe), ".exe")) return error.InvalidShellProgram;
                    return gpa.dupe(u8, exe);
                },
                .relative => {
                    // Only plain names may be resolved on PATH; never resolve relative paths.
                    if (exe.len == 0 or std.mem.findAny(u8, exe, "\\/:") != null) return error.InvalidShellProgram;
                    const ext = std.fs.path.extension(exe);
                    if (ext.len != 0 and !std.ascii.eqlIgnoreCase(ext, ".exe")) return error.InvalidShellProgram;
                    const name = if (ext.len == 0) try std.mem.concat(gpa, u8, &.{ exe, ".exe" }) else exe;
                    defer if (ext.len == 0) gpa.free(name);
                    return (try searchHostPath(gpa, io, options, name)) orelse error.ShellProgramNotFound;
                },
                else => return error.InvalidShellProgram,
            }
        },
    }
}

fn searchHostPath(gpa: std.mem.Allocator, io: std.Io, options: Terminal.Options, name: []const u8) !?[]const u8 {
    // Read the host PATH, never the environment this launch will install in the child.
    const path = (Environ{ .block = .global }).getAlloc(gpa, "PATH") catch |err| switch (err) {
        error.EnvironmentVariableMissing => return null,
        else => |e| return e,
    };
    defer gpa.free(path);
    const buffer = try gpa.alloc(u8, 4 * path_capacity);
    defer gpa.free(buffer);
    const current = try realPath(io, ".", buffer[0..path_capacity]) orelse return null;
    const cwd = if (options.cwd) |path_to_check|
        try realPath(io, path_to_check, buffer[path_capacity..][0..path_capacity]) orelse return null
    else
        current;
    const workspace = if (options.workspace_root) |root|
        try realPath(io, root, buffer[2 * path_capacity ..][0..path_capacity]) orelse return null
    else
        null;
    return findOnPath(gpa, io, path, name, .{ .dirs = &.{ current, cwd }, .tree = workspace }, buffer[3 * path_capacity ..]);
}

const path_capacity = w.PATH_MAX_WIDE * 3;

const ExcludedPaths = struct {
    dirs: []const []const u8 = &.{},
    tree: ?[]const u8 = null,
};

fn findOnPath(gpa: std.mem.Allocator, io: std.Io, path: []const u8, name: []const u8, excluded: ExcludedPaths, buffer: []u8) !?[]const u8 {
    var entries = std.mem.splitScalar(u8, path, ';');
    while (entries.next()) |entry| {
        const folder = std.mem.trim(u8, entry, " \t\"");
        switch (std.fs.path.getWin32PathType(u8, folder)) {
            .drive_absolute, .unc_absolute => {},
            else => continue, // Empty, relative, and drive-relative entries are never safe.
        }
        const exe = try std.fs.path.join(gpa, &.{ folder, name });
        defer gpa.free(exe);
        if (!try isExecutableFile(gpa, exe)) continue;
        if (try outsideWorkingDirs(io, folder, excluded, buffer, .directory) == null) continue;
        const resolved = try outsideWorkingDirs(io, exe, excluded, buffer, .executable) orelse continue;
        if (std.ascii.eqlIgnoreCase(std.fs.path.extension(resolved), ".exe")) return try gpa.dupe(u8, resolved);
    }
    return null;
}

fn realPath(io: std.Io, path: []const u8, buffer: []u8) !?[]const u8 {
    const len = std.Io.Dir.cwd().realPathFile(io, path, buffer) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return null,
    };
    return std.mem.trimEnd(u8, buffer[0..len], "\\/");
}

fn outsideWorkingDirs(io: std.Io, path: []const u8, excluded: ExcludedPaths, buffer: []u8, kind: enum { directory, executable }) !?[]const u8 {
    const resolved = try realPath(io, path, buffer) orelse return null;
    const directory = switch (kind) {
        .directory => resolved,
        .executable => std.mem.trimEnd(u8, std.fs.path.dirnameWindows(resolved) orelse return null, "\\/"),
    };
    for (excluded.dirs) |root| {
        if (w.eqlIgnoreCaseWtf8(directory, root)) return null;
    }
    if (excluded.tree) |root| {
        if (resolved.len >= root.len and
            (resolved.len == root.len or std.fs.path.isSep(resolved[root.len])) and
            w.eqlIgnoreCaseWtf8(resolved[0..root.len], root)) return null;
    }
    return resolved;
}

fn systemPath(gpa: std.mem.Allocator, suffix: []const u8) ![]const u8 {
    const dir = try std.unicode.wtf16LeToWtf8Alloc(gpa, w.getSystemDirectoryWtf16Le());
    defer gpa.free(dir);
    return std.mem.concat(gpa, u8, &.{ dir, suffix });
}

fn installedPwsh(gpa: std.mem.Allocator) !?[]const u8 {
    // Ask Windows for Program Files, not the user-configurable process or child PATH.
    const program_files = comptime w.GUID.parse("{905e63b6-c1bf-494e-b29c-65b732d3d21a}");
    var path: ?w.LPWSTR = null;
    const result = SHGetKnownFolderPath(&program_files, 0, null, &path);
    defer CoTaskMemFree(path);
    if (result < 0) return null;
    const dir = try std.unicode.wtf16LeToWtf8Alloc(gpa, std.mem.span(path orelse return null));
    defer gpa.free(dir);
    const exe = try std.mem.concat(gpa, u8, &.{ dir, "\\PowerShell\\7\\pwsh.exe" });
    errdefer gpa.free(exe);
    if (try isExecutableFile(gpa, exe)) return exe;
    gpa.free(exe);
    return null;
}

test "shell search excludes working directories exactly and workspace trees recursively" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "workspace/bin");
    try tmp.dir.createDirPath(t.io, "workspace-other");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "workspace/probe.exe", .data = "" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "workspace/bin/probe.exe", .data = "" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "workspace-other/probe.exe", .data = "" });

    const root = try tmp.dir.realPathFileAlloc(t.io, "workspace", t.allocator);
    defer t.allocator.free(root);
    const blocked = try tmp.dir.realPathFileAlloc(t.io, "workspace/bin", t.allocator);
    defer t.allocator.free(blocked);
    const allowed = try tmp.dir.realPathFileAlloc(t.io, "workspace-other", t.allocator);
    defer t.allocator.free(allowed);
    const buffer = try t.allocator.alloc(u8, path_capacity);
    defer t.allocator.free(buffer);
    const path = try std.mem.join(t.allocator, ";", &.{ "", ".", "C:relative", blocked, allowed });
    defer t.allocator.free(path);

    try t.expectEqual(@as(?[]const u8, null), try findOnPath(t.allocator, t.io, root, "probe.exe", .{ .dirs = &.{root} }, buffer));
    const nested = (try findOnPath(t.allocator, t.io, blocked, "probe.exe", .{ .dirs = &.{root} }, buffer)) orelse return error.TestUnexpectedResult;
    defer t.allocator.free(nested);
    try t.expectEqualStrings(blocked, std.fs.path.dirnameWindows(nested).?);

    const result = (try findOnPath(t.allocator, t.io, path, "probe.exe", .{ .tree = root }, buffer)) orelse return error.TestUnexpectedResult;
    defer t.allocator.free(result);
    try t.expectEqualStrings("probe.exe", std.fs.path.basenameWindows(result));
    try t.expectEqualStrings(allowed, std.fs.path.dirnameWindows(result).?);
}

test "system shell resolves to an absolute executable" {
    const t = std.testing;
    const exe = try resolveShell(t.allocator, t.io, .{});
    defer t.allocator.free(exe);
    try t.expect(std.fs.path.isAbsoluteWindows(exe));
    try t.expect(try isExecutableFile(t.allocator, exe));
    const name = std.fs.path.basenameWindows(exe);
    try t.expect(std.ascii.eqlIgnoreCase(name, "pwsh.exe") or
        std.ascii.eqlIgnoreCase(name, "powershell.exe") or std.ascii.eqlIgnoreCase(name, "cmd.exe"));
}

fn isExecutableFile(gpa: std.mem.Allocator, exe: []const u8) !bool {
    const path = try std.unicode.wtf8ToWtf16LeAllocZ(gpa, exe);
    defer gpa.free(path);
    const attrs = GetFileAttributesW(path.ptr);
    return attrs != 0xffffffff and attrs & 0x10 == 0;
}

fn inputPipe(io: std.Io) !struct { console: Handle, parent: Handle } {
    const prefix = utf16("\\\\.\\pipe\\zigui-conpty-");
    var random: [16]u8 = undefined;
    try io.randomSecure(&random);
    const hex = std.fmt.bytesToHex(random, .lower);
    var name: [prefix.len + hex.len:0]u16 = undefined;
    @memcpy(name[0..prefix.len], prefix);
    for (hex, name[prefix.len..]) |ch, *unit| unit.* = ch;
    name[name.len] = 0;

    const pipe_access_inbound = 1;
    const file_flag_first_pipe_instance = 0x00080000;
    const pipe_reject_remote_clients = 8;
    const server = CreateNamedPipeW(&name, pipe_access_inbound | file_flag_first_pipe_instance, pipe_reject_remote_clients, 1, 0, 4096, 0, null);
    if (server == w.INVALID_HANDLE_VALUE) return error.TerminalPipeFailed;
    errdefer w.CloseHandle(server);
    const generic_write = 0x40000000;
    const open_existing = 3;
    const file_flag_overlapped = 0x40000000;
    const client = CreateFileW(&name, generic_write, 0, null, open_existing, file_flag_overlapped, null);
    if (client == w.INVALID_HANDLE_VALUE) return error.TerminalPipeFailed;
    errdefer w.CloseHandle(client);
    if (!ConnectNamedPipe(server, null).toBool() and w.GetLastError() != .PIPE_CONNECTED) return error.TerminalPipeFailed;
    return .{ .console = server, .parent = client };
}

pub fn read(output: Handle, buffer: []u8) ?[]u8 {
    var len: u32 = undefined;
    if (!ReadFile(output, buffer.ptr, @intCast(buffer.len), &len, null).toBool() or len == 0) return null;
    return buffer[0..len];
}

pub fn event(manual_reset: bool) !Handle {
    return CreateEventW(null, if (manual_reset) .TRUE else .FALSE, .FALSE, null) orelse error.TerminalEventFailed;
}

pub fn signal(handle: Handle) void {
    // Handles stay valid through the owner/worker join.
    _ = SetEvent(handle);
}

pub const infinite = 0xffffffff;
pub const wait_timeout = 258;

pub fn wait(handles: []const Handle, timeout_ms: u32) u32 {
    return WaitForMultipleObjects(@intCast(handles.len), handles.ptr, .FALSE, timeout_ms);
}

const AttributeList = opaque {};
const StartupInfoEx = extern struct { startup: w.STARTUPINFOW, attributes: *AttributeList };
const Overlapped = extern struct {
    internal: usize = 0,
    internal_high: usize = 0,
    offset: u64 align(@alignOf(usize)) = 0,
    event: Handle,
};
const JobLimits = extern struct {
    basic: extern struct {
        per_process_user_time: i64,
        per_job_user_time: i64,
        flags: u32,
        min_working_set: usize,
        max_working_set: usize,
        active_process_limit: u32,
        affinity: usize,
        priority: u32,
        scheduling: u32,
    },
    io_counters: [6]u64,
    process_memory: usize,
    job_memory: usize,
    peak_process_memory: usize,
    peak_job_memory: usize,
};

extern "shell32" fn SHGetKnownFolderPath(*const w.GUID, u32, ?Handle, *?w.LPWSTR) callconv(.winapi) i32;
extern "ole32" fn CoTaskMemFree(?*anyopaque) callconv(.winapi) void;
extern "user32" fn MessageBeep(u32) callconv(.winapi) w.BOOL;
extern "kernel32" fn GetFileAttributesW(w.LPCWSTR) callconv(.winapi) u32;
extern "kernel32" fn CreatePseudoConsole(w.COORD, Handle, Handle, u32, *Handle) callconv(.winapi) i32;
extern "kernel32" fn ResizePseudoConsole(Handle, w.COORD) callconv(.winapi) i32;
extern "kernel32" fn ClosePseudoConsole(Handle) callconv(.winapi) void;
extern "kernel32" fn CreateJobObjectW(?*const w.SECURITY_ATTRIBUTES, ?w.LPCWSTR) callconv(.winapi) ?Handle;
extern "kernel32" fn SetInformationJobObject(Handle, u32, *const anyopaque, u32) callconv(.winapi) w.BOOL;
extern "kernel32" fn InitializeProcThreadAttributeList(?*AttributeList, u32, u32, *usize) callconv(.winapi) w.BOOL;
extern "kernel32" fn UpdateProcThreadAttribute(*AttributeList, u32, usize, *const anyopaque, usize, ?*anyopaque, ?*usize) callconv(.winapi) w.BOOL;
extern "kernel32" fn DeleteProcThreadAttributeList(*AttributeList) callconv(.winapi) void;
extern "kernel32" fn CreatePipe(*Handle, *Handle, ?*const w.SECURITY_ATTRIBUTES, u32) callconv(.winapi) w.BOOL;
extern "kernel32" fn CreateNamedPipeW(w.LPCWSTR, u32, u32, u32, u32, u32, u32, ?*const w.SECURITY_ATTRIBUTES) callconv(.winapi) Handle;
extern "kernel32" fn CreateFileW(w.LPCWSTR, u32, u32, ?*const w.SECURITY_ATTRIBUTES, u32, u32, ?Handle) callconv(.winapi) Handle;
extern "kernel32" fn ConnectNamedPipe(Handle, ?*Overlapped) callconv(.winapi) w.BOOL;
extern "kernel32" fn CreateEventW(?*const w.SECURITY_ATTRIBUTES, w.BOOL, w.BOOL, ?w.LPCWSTR) callconv(.winapi) ?Handle;
extern "kernel32" fn SetEvent(Handle) callconv(.winapi) w.BOOL;
extern "kernel32" fn ResetEvent(Handle) callconv(.winapi) w.BOOL;
extern "kernel32" fn WaitForMultipleObjects(u32, [*]const Handle, w.BOOL, u32) callconv(.winapi) u32;
extern "kernel32" fn ReadFile(Handle, [*]u8, u32, *u32, ?*Overlapped) callconv(.winapi) w.BOOL;
extern "kernel32" fn WriteFile(Handle, [*]const u8, u32, ?*u32, *Overlapped) callconv(.winapi) w.BOOL;
extern "kernel32" fn GetOverlappedResult(Handle, *Overlapped, *u32, w.BOOL) callconv(.winapi) w.BOOL;
extern "kernel32" fn CancelIoEx(Handle, *Overlapped) callconv(.winapi) w.BOOL;
