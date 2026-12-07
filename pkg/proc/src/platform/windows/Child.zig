//! Windows 10+ child process with anonymous pipes and atomic Job Object membership.
const Child = @This();
const std = @import("std");
const builtin = @import("builtin");
const w = std.os.windows;
const api = @import("process_api.zig");
const command_line = @import("command_line.zig");
const File = std.Io.File;
const Allocator = std.mem.Allocator;

// Internal handles. Borrow pipes through the accessors; do not mutate these fields.
process: w.HANDLE,
job: ?w.HANDLE,
stdin: ?File,
stdout: File,
stderr: File,

/// Inputs borrowed only for the duration of spawn. All strings use Windows WTF-8.
pub const SpawnOptions = struct {
    /// `argv[0]` must be a fully qualified native executable path. No shell or PATH search.
    argv: []const []const u8,
    /// Replacement environment; null inherits the parent's environment.
    env: ?*const std.process.Environ.Map = null,
    /// Child working directory; null inherits the parent's working directory.
    cwd: ?[]const u8 = null,
};

/// Launch errors; JobSetupFailed includes hosts that disallow nesting in the current job.
pub const SpawnError = Allocator.Error || error{
    UnsupportedPlatform,
    InvalidArgument,
    InvalidWtf8,
    CommandLineTooLong,
    FileNotFound,
    InvalidWorkingDirectory,
    InvalidExecutable,
    AccessDenied,
    PipeSetupFailed,
    JobSetupFailed,
    AttributeSetupFailed,
    CreateProcessFailed,
};

/// Launches a headless child with stdin, stdout, and stderr piped. The returned child owns
/// all handles and must be deinitialized; do not copy it. Drain both output pipes while
/// writing if the child can fill either pipe. Calls on the owner require synchronization.
/// Other launchers in this process must also use explicit handle lists: Win32 exposes the
/// child-side handles as inheritable while this call is preparing its handle list.
pub fn spawn(allocator: Allocator, options: SpawnOptions) SpawnError!Child {
    if (comptime builtin.os.tag != .windows) return error.UnsupportedPlatform;
    if (options.argv.len == 0 or !qualifiedPath(options.argv[0])) return error.InvalidArgument;
    const command = try command_line.encode(allocator, options.argv);
    defer allocator.free(command);
    const exe = try std.unicode.wtf8ToWtf16LeAllocZ(allocator, options.argv[0]);
    defer allocator.free(exe);
    const cwd = if (options.cwd) |path| blk: {
        if (path.len == 0 or std.mem.findScalar(u8, path, 0) != null) {
            return error.InvalidArgument;
        }
        break :blk try std.unicode.wtf8ToWtf16LeAllocZ(allocator, path);
    } else null;
    defer if (cwd) |path| allocator.free(path);
    const env = if (options.env) |map| blk: {
        for (map.values()) |value| {
            if (std.mem.findScalar(u8, value, 0) != null) return error.InvalidArgument;
        }
        break :blk try map.createWindowsBlock(allocator, .{});
    } else null;
    defer if (env) |block| {
        std.crypto.secureZero(u16, @constCast(block.slice));
        block.deinit(allocator);
    };

    const job = api.CreateJobObjectW(null, null) orelse return error.JobSetupFailed;
    errdefer w.CloseHandle(job);
    var limits = std.mem.zeroes(api.ExtendedLimitInformation);
    limits.basic.limit_flags = api.job_object_limit_kill_on_job_close;
    if (!api.SetInformationJobObject(
        job,
        api.job_object_extended_limit_information,
        &limits,
        @sizeOf(api.ExtendedLimitInformation),
    ).toBool()) return error.JobSetupFailed;

    const input = try Pipe.init(.input);
    defer w.CloseHandle(input.child);
    errdefer w.CloseHandle(input.parent);
    const output = try Pipe.init(.output);
    defer w.CloseHandle(output.child);
    errdefer w.CloseHandle(output.parent);
    const diagnostic = try Pipe.init(.output);
    defer w.CloseHandle(diagnostic.child);
    errdefer w.CloseHandle(diagnostic.parent);

    const inherit = [3]w.HANDLE{ input.child, output.child, diagnostic.child };
    const jobs = [1]w.HANDLE{job};
    var size: usize = 0;
    // The null-list sizing call is expected to fail with INSUFFICIENT_BUFFER.
    _ = api.InitializeProcThreadAttributeList(null, 2, 0, &size);
    if (size == 0 or w.GetLastError() != .INSUFFICIENT_BUFFER) return error.AttributeSetupFailed;
    const storage = try allocator.alignedAlloc(u8, .of(usize), size);
    defer allocator.free(storage);
    const attrs: *api.AttributeList = @ptrCast(storage.ptr);
    if (!api.InitializeProcThreadAttributeList(attrs, 2, 0, &size).toBool()) {
        return error.AttributeSetupFailed;
    }
    defer api.DeleteProcThreadAttributeList(attrs);
    if (!api.UpdateProcThreadAttribute(
        attrs,
        0,
        api.proc_thread_attribute_handle_list,
        &inherit,
        @sizeOf(@TypeOf(inherit)),
        null,
        null,
    ).toBool()) return error.AttributeSetupFailed;
    // Assign as part of process creation: no gap in which a dying parent can orphan a child.
    if (!api.UpdateProcThreadAttribute(
        attrs,
        0,
        api.proc_thread_attribute_job_list,
        &jobs,
        @sizeOf(@TypeOf(jobs)),
        null,
        null,
    ).toBool()) return error.JobSetupFailed;

    var info: api.StartupInfoEx = .{
        .startup = std.mem.zeroes(w.STARTUPINFOW),
        .attributes = attrs,
    };
    info.startup.cb = @sizeOf(api.StartupInfoEx);
    info.startup.dwFlags = w.STARTF_USESTDHANDLES;
    info.startup.hStdInput = input.child;
    info.startup.hStdOutput = output.child;
    info.startup.hStdError = diagnostic.child;
    var process: w.PROCESS.INFORMATION = undefined;
    if (!w.kernel32.CreateProcessW(
        exe.ptr,
        command.ptr,
        null,
        null,
        .TRUE,
        .{
            .create_unicode_environment = true,
            .extended_startupinfo_present = true,
            .create_no_window = true,
        },
        if (env) |block| block.slice.ptr else null,
        if (cwd) |path| path.ptr else null,
        &info.startup,
        &process,
    ).toBool()) return switch (w.GetLastError()) {
        .FILE_NOT_FOUND, .PATH_NOT_FOUND => error.FileNotFound,
        .DIRECTORY => error.InvalidWorkingDirectory,
        .ACCESS_DENIED => error.AccessDenied,
        .BAD_EXE_FORMAT,
        .EXE_MACHINE_TYPE_MISMATCH,
        .INVALID_EXE_SIGNATURE,
        .EXE_MARKED_INVALID,
        => error.InvalidExecutable,
        else => error.CreateProcessFailed,
    };
    w.CloseHandle(process.hThread);
    return .{
        .process = process.hProcess,
        .job = job,
        .stdin = pipeFile(input.parent),
        .stdout = pipeFile(output.parent),
        .stderr = pipeFile(diagnostic.parent),
    };
}

/// Borrows the write end of stdin until closeStdin or deinit. Do not close the borrowed file.
/// Use streaming I/O on only one writer thread.
pub fn stdinFile(self: *const Child) ?File {
    return self.stdin;
}

/// Borrows the read end of stdout until deinit. Do not close it; use one streaming reader.
pub fn stdoutFile(self: *const Child) File {
    return self.stdout;
}

/// Borrows the read end of stderr until deinit. Do not close it; use one streaming reader.
pub fn stderrFile(self: *const Child) File {
    return self.stderr;
}

/// Closes stdin, signaling EOF to the child. Idempotent; finish all writes first.
pub fn closeStdin(self: *Child) void {
    if (self.stdin) |file| w.CloseHandle(file.handle);
    self.stdin = null;
}

/// The process ID remains reserved while this child owns its process handle.
pub fn processId(self: *const Child) u32 {
    return api.GetProcessId(self.process);
}

/// True only for a live process in this child's job, including descendants.
pub fn ownsProcess(self: *const Child, pid: u32) bool {
    const job = self.job orelse return false;
    const process = api.OpenProcess(0x00101000, .FALSE, pid) orelse return false;
    defer w.CloseHandle(process);
    var member: w.BOOL = .FALSE;
    return api.IsProcessInJob(process, job, &member).toBool() and member.toBool() and
        api.WaitForSingleObject(process, 0) == api.wait_timeout;
}

/// Requests termination of the entire job, even if the root process has already exited.
/// Idempotent. Does not close the pipes or wait for exit.
pub fn terminate(self: *Child) void {
    if (self.job) |job| w.CloseHandle(job);
    self.job = null;
}

/// An OS error occurred while waiting or fetching the child's exit code.
pub const WaitError = error{WaitFailed};

/// Waits for the root process without consuming any handles. Drain pipes concurrently; a full
/// output pipe can prevent the child from exiting. Returns the full Windows exit code.
pub fn wait(self: *const Child) WaitError!u32 {
    return (try self.waitTimeout(null)).?;
}

/// As wait, but returns null on timeout. Null waits indefinitely; finite times are in ms.
pub fn waitTimeout(self: *const Child, timeout_ms: ?u32) WaitError!?u32 {
    const timeout = if (timeout_ms) |ms| @min(ms, api.infinite - 1) else api.infinite;
    switch (api.WaitForSingleObject(self.process, timeout)) {
        api.wait_object_0 => {
            var code: u32 = undefined;
            if (!api.GetExitCodeProcess(self.process, &code).toBool()) return error.WaitFailed;
            return code;
        },
        api.wait_timeout => return null,
        else => return error.WaitFailed,
    }
}

/// Terminates the tree and releases all handles. Finish using all borrowed pipe files first.
pub fn deinit(self: *Child) void {
    self.terminate();
    self.closeStdin();
    w.CloseHandle(self.stdout.handle);
    w.CloseHandle(self.stderr.handle);
    w.CloseHandle(self.process);
    self.* = undefined;
}

fn qualifiedPath(path: []const u8) bool {
    return (path.len >= 3 and std.ascii.isAlphabetic(path[0]) and path[1] == ':' and
        std.fs.path.isSep(path[2])) or
        (path.len >= 2 and std.fs.path.isSep(path[0]) and
            std.fs.path.isSep(path[1]));
}

fn pipeFile(handle: w.HANDLE) File {
    return .{ .handle = handle, .flags = .{ .nonblocking = false } };
}

const Pipe = struct {
    child: w.HANDLE,
    parent: w.HANDLE,

    fn init(direction: enum { input, output }) error{PipeSetupFailed}!Pipe {
        var read: w.HANDLE = undefined;
        var write: w.HANDLE = undefined;
        // The parent ends must never be inheritable, even while a launch is in progress.
        if (!api.CreatePipe(&read, &write, null, 0).toBool()) return error.PipeSetupFailed;
        errdefer w.CloseHandle(read);
        errdefer w.CloseHandle(write);
        const pipe: Pipe = switch (direction) {
            .input => .{ .child = read, .parent = write },
            .output => .{ .child = write, .parent = read },
        };
        const flag = api.handle_flag_inherit;
        if (!api.SetHandleInformation(pipe.child, flag, flag).toBool()) {
            return error.PipeSetupFailed;
        }
        return pipe;
    }
};
