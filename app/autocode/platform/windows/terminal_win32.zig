//! ConPTY owns synchronous pipe ends. The parent reads output on a dedicated thread
//! and uses an overlapped input handle so shutdown can interrupt a stalled write.
const std = @import("std");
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

    pub fn start(gpa: std.mem.Allocator, io: std.Io, cwd: ?[]const u8) !Session {
        const directory = if (cwd) |path| blk: {
            if (path.len == 0 or std.mem.findScalar(u8, path, 0) != null) return error.InvalidWorkingDirectory;
            break :blk try std.unicode.wtf8ToWtf16LeAllocZ(gpa, path);
        } else null;
        defer if (directory) |path| gpa.free(path);

        var exe: [260]u16 = undefined;
        const sys_len = GetSystemDirectoryW(&exe, exe.len);
        const suffix = utf16("\\cmd.exe");
        if (sys_len == 0 or sys_len >= exe.len - suffix.len) return error.SystemShellNotFound;
        @memcpy(exe[sys_len..][0 .. suffix.len + 1], suffix[0 .. suffix.len + 1]);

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
        if (CreatePseudoConsole(.{ .X = 120, .Y = 32 }, input.console, console_output, 0, &hpc) < 0)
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
        // /d disables cmd AutoRun registry entries. No startup command, profile, or PATH lookup.
        var command = utf16("cmd.exe /d").*;
        var process: w.PROCESS.INFORMATION = undefined;
        if (!w.kernel32.CreateProcessW(
            @ptrCast(&exe),
            &command,
            null,
            null,
            .FALSE,
            .{ .extended_startupinfo_present = true },
            null,
            if (directory) |path| path.ptr else null,
            &startup.startup,
            &process,
        ).toBool()) return switch (w.GetLastError()) {
            .DIRECTORY => error.InvalidWorkingDirectory,
            else => error.CreateTerminalShellFailed,
        };
        w.CloseHandle(process.hThread);
        return .{ .console = hpc, .job = job, .process = process.hProcess, .input = input.parent, .output = output, .write_event = write_event };
    }

    /// Takes care of everything except `output`, which must already be closed or draining.
    pub fn close(self: Session) void {
        w.CloseHandle(self.job); // Also terminates detached descendants of cmd.
        // Avoid closing the pseudoconsole while cmd is still connecting during startup.
        _ = wait(&.{self.process}, 1000);
        w.CloseHandle(self.process);
        w.CloseHandle(self.input);
        w.CloseHandle(self.write_event);
        ClosePseudoConsole(self.console);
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

extern "kernel32" fn GetSystemDirectoryW([*]u16, u32) callconv(.winapi) u32;
extern "kernel32" fn CreatePseudoConsole(w.COORD, Handle, Handle, u32, *Handle) callconv(.winapi) i32;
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
