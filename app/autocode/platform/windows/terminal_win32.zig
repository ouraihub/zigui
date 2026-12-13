//! ConPTY owns synchronous pipe ends. The parent reads output on a dedicated thread
//! and uses an overlapped input handle so shutdown can interrupt a stalled write.
const std = @import("std");
const Terminal = @import("terminal.zig").Terminal;
const contract = @import("autocode_terminal_contract");
const command_line = @import("zigui_proc").windows_command_line;
const w = std.os.windows;
const Handle = w.HANDLE;
const utf16 = std.unicode.utf8ToUtf16LeStringLiteral;
const api = @import("terminal_api.zig");
const shell = @import("terminal_shell.zig");
const environment = @import("terminal_environment.zig");

/// The writer thread owns the session; the output reader owns its separate pipe end.
pub const Session = struct {
    console: Handle,
    job: Handle,
    process: Handle,
    input: Handle,
    output: Handle,
    write_event: Handle,
    /// Ownership transfers to Terminal; close only releases the native session.
    shell_name: []const u8,

    /// Borrows options for this call; Terminal takes the returned shell name.
    pub fn start(gpa: std.mem.Allocator, io: std.Io, options: Terminal.Options) !Session {
        const directory = if (options.cwd) |path| blk: {
            if (path.len == 0 or std.mem.findScalar(u8, path, 0) != null)
                return error.InvalidWorkingDirectory;
            break :blk try std.unicode.wtf8ToWtf16LeAllocZ(gpa, path);
        } else null;
        defer if (directory) |path| gpa.free(path);

        const exe = try shell.resolveShell(gpa, io, .{
            .shell = options.shell,
            .cwd = options.cwd,
            .workspace_root = options.workspace_root,
        });
        defer gpa.free(exe);
        const exe_w = try std.unicode.wtf8ToWtf16LeAllocZ(gpa, exe);
        defer gpa.free(exe_w);
        const basename = std.fs.path.basenameWindows(exe);
        const args: []const []const u8 = switch (options.shell) {
            .system => &.{},
            .program => |program| program.args,
        };
        // Disable cmd AutoRun unless the user supplied exact arguments.
        const default_cmd = args.len == 0 and std.ascii.eqlIgnoreCase(basename, "cmd.exe");
        const shell_args: []const []const u8 = if (default_cmd) &.{"/d"} else args;
        const argv = try gpa.alloc([]const u8, 1 + shell_args.len);
        defer gpa.free(argv);
        argv[0] = exe;
        @memcpy(argv[1..], shell_args);
        const command = try command_line.encode(gpa, argv);
        defer gpa.free(command);
        const env = try environment.childEnvironment(gpa, .{
            .base_env = options.base_env,
            .env = options.env,
            .venv = options.venv,
        });
        defer if (env) |block| {
            std.crypto.secureZero(u16, @constCast(block.slice));
            block.deinit(gpa);
        };
        const shell_name = try gpa.dupe(u8, basename);
        errdefer gpa.free(shell_name);

        const job = api.CreateJobObjectW(null, null) orelse return error.TerminalJobSetupFailed;
        errdefer w.CloseHandle(job);
        var limits = std.mem.zeroes(api.JobLimits);
        limits.basic.flags = 0x2000; // JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE, no breakaway.
        if (!api.SetInformationJobObject(job, 9, &limits, @sizeOf(api.JobLimits)).toBool())
            return error.TerminalJobSetupFailed;

        // Run after all pipe defers: on failure no output reader exists yet.
        var console: ?Handle = null;
        errdefer if (console) |handle| api.ClosePseudoConsole(handle);

        const input = try inputPipe(io);
        defer w.CloseHandle(input.console);
        errdefer w.CloseHandle(input.parent);
        const write_event = try event(true);
        errdefer w.CloseHandle(write_event);

        var output: Handle = undefined;
        var console_output: Handle = undefined;
        if (!api.CreatePipe(&output, &console_output, null, 0).toBool())
            return error.TerminalPipeFailed;
        defer w.CloseHandle(console_output);
        errdefer w.CloseHandle(output);
        var hpc: Handle = undefined;
        if (api.CreatePseudoConsole(
            coord(options.size),
            input.console,
            console_output,
            0,
            &hpc,
        ) < 0) return error.CreatePseudoConsoleFailed;
        console = hpc;

        var size: usize = 0;
        _ = api.InitializeProcThreadAttributeList(null, 2, 0, &size);
        if (size == 0 or w.GetLastError() != .INSUFFICIENT_BUFFER)
            return error.TerminalAttributeSetupFailed;
        const storage = try gpa.alignedAlloc(u8, .of(usize), size);
        defer gpa.free(storage);
        const attrs: *api.AttributeList = @ptrCast(storage.ptr);
        if (!api.InitializeProcThreadAttributeList(attrs, 2, 0, &size).toBool())
            return error.TerminalAttributeSetupFailed;
        defer api.DeleteProcThreadAttributeList(attrs);
        // PSEUDOCONSOLE takes the handle itself (not a pointer to a handle).
        if (!api.UpdateProcThreadAttribute(
            attrs,
            0,
            0x00020016,
            hpc,
            @sizeOf(Handle),
            null,
            null,
        ).toBool()) return error.TerminalAttributeSetupFailed;
        // JOB_LIST assigns membership atomically, before the shell can create another process.
        if (!api.UpdateProcThreadAttribute(
            attrs,
            0,
            0x0002000D,
            @ptrCast(&job),
            @sizeOf(Handle),
            null,
            null,
        ).toBool()) return error.TerminalJobSetupFailed;

        var startup: api.StartupInfoEx = .{
            .startup = std.mem.zeroes(w.STARTUPINFOW),
            .attributes = attrs,
        };
        startup.startup.cb = @sizeOf(api.StartupInfoEx);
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
        api.ClosePseudoConsole(self.console);
    }

    /// Resize the attached console on the writer thread.
    pub fn resize(self: Session, size: contract.Size) bool {
        return api.ResizePseudoConsole(self.console, coord(size)) >= 0;
    }

    /// Finish or cancel each overlapped operation before returning the borrowed buffer.
    pub fn write(self: Session, bytes: []const u8, stop: Handle, reader: Handle) bool {
        var remaining = bytes;
        while (remaining.len != 0) {
            if (!api.ResetEvent(self.write_event).toBool()) return false;
            var op: api.Overlapped = .{ .event = self.write_event };
            if (!api.WriteFile(
                self.input,
                remaining.ptr,
                @intCast(remaining.len),
                null,
                &op,
            ).toBool()) {
                if (w.GetLastError() != .IO_PENDING) return false;
                // Completion loses to cancellation, process exit, or a dead output pipe.
                if (wait(&.{ stop, self.process, reader, self.write_event }, infinite) != 3) {
                    _ = api.CancelIoEx(self.input, &op);
                    var ignored: u32 = undefined;
                    _ = api.GetOverlappedResult(self.input, &op, &ignored, .TRUE);
                    return false;
                }
            }
            var written: u32 = undefined;
            if (!api.GetOverlappedResult(self.input, &op, &written, .FALSE).toBool())
                return false;
            if (written == 0) return false;
            remaining = remaining[written..];
        }
        return true;
    }
};

fn coord(size: contract.Size) w.COORD {
    return .{ .X = @intCast(size.cols), .Y = @intCast(size.rows) };
}

/// Play the default Windows notification sound.
pub fn systemBell() void {
    _ = api.MessageBeep(0); // MB_OK: the Windows system default sound.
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
    const server = api.CreateNamedPipeW(
        &name,
        pipe_access_inbound | file_flag_first_pipe_instance,
        pipe_reject_remote_clients,
        1,
        0,
        4096,
        0,
        null,
    );
    if (server == w.INVALID_HANDLE_VALUE) return error.TerminalPipeFailed;
    errdefer w.CloseHandle(server);
    const generic_write = 0x40000000;
    const open_existing = 3;
    const file_flag_overlapped = 0x40000000;
    const client = api.CreateFileW(
        &name,
        generic_write,
        0,
        null,
        open_existing,
        file_flag_overlapped,
        null,
    );
    if (client == w.INVALID_HANDLE_VALUE) return error.TerminalPipeFailed;
    errdefer w.CloseHandle(client);
    if (!api.ConnectNamedPipe(server, null).toBool() and w.GetLastError() != .PIPE_CONNECTED)
        return error.TerminalPipeFailed;
    return .{ .console = server, .parent = client };
}

/// Blocks on the reader thread; returns a slice into buffer or null at EOF or failure.
pub fn read(output: Handle, buffer: []u8) ?[]u8 {
    var len: u32 = undefined;
    if (!api.ReadFile(output, buffer.ptr, @intCast(buffer.len), &len, null).toBool() or len == 0)
        return null;
    return buffer[0..len];
}

/// Creates an unsignaled event. Close its handle after all waiters have joined.
pub fn event(manual_reset: bool) !Handle {
    return api.CreateEventW(null, if (manual_reset) .TRUE else .FALSE, .FALSE, null) orelse
        error.TerminalEventFailed;
}

/// Wake a waiter without transferring handle ownership.
pub fn signal(handle: Handle) void {
    // Handles stay valid through the owner/worker join.
    _ = api.SetEvent(handle);
}

pub const infinite = 0xffffffff;
pub const wait_timeout = 258;

/// Returns the first ready index or the native timeout/failure code.
pub fn wait(handles: []const Handle, timeout_ms: u32) u32 {
    return api.WaitForMultipleObjects(@intCast(handles.len), handles.ptr, .FALSE, timeout_ms);
}

test {
    _ = shell;
    _ = environment;
}
