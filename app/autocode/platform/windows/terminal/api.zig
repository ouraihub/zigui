//! Windows ABI for shell discovery, process jobs, ConPTY and its pipes.
//! Handles stay valid through each wait. Byte counts are in bytes; overlapped buffers
//! and operation storage must live until completion, including after CancelIoEx.
const std = @import("std");
const w = std.os.windows;
const Handle = w.HANDLE;

pub const AttributeList = opaque {};
pub const StartupInfoEx = extern struct { startup: w.STARTUPINFOW, attributes: *AttributeList };
pub const Overlapped = extern struct {
    internal: usize = 0,
    internal_high: usize = 0,
    offset: u64 align(@alignOf(usize)) = 0,
    event: Handle,
};
pub const JobLimits = extern struct {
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

/// On success, release the returned UTF-16 path with CoTaskMemFree.
pub extern "shell32" fn SHGetKnownFolderPath(
    *const w.GUID,
    u32,
    ?Handle,
    *?w.LPWSTR,
) callconv(.winapi) i32;
pub extern "ole32" fn CoTaskMemFree(?*anyopaque) callconv(.winapi) void;
pub extern "user32" fn MessageBeep(u32) callconv(.winapi) w.BOOL;
pub extern "kernel32" fn GetFileAttributesW(w.LPCWSTR) callconv(.winapi) u32;

/// Close the pseudoconsole with ClosePseudoConsole, not CloseHandle.
pub extern "kernel32" fn CreatePseudoConsole(
    w.COORD,
    Handle,
    Handle,
    u32,
    *Handle,
) callconv(.winapi) i32;
pub extern "kernel32" fn ResizePseudoConsole(Handle, w.COORD) callconv(.winapi) i32;
pub extern "kernel32" fn ClosePseudoConsole(Handle) callconv(.winapi) void;

/// Job handles, like pipe and event handles, are owned and closed with CloseHandle.
pub extern "kernel32" fn CreateJobObjectW(
    ?*const w.SECURITY_ATTRIBUTES,
    ?w.LPCWSTR,
) callconv(.winapi) ?Handle;
pub extern "kernel32" fn SetInformationJobObject(
    Handle,
    u32,
    *const anyopaque,
    u32,
) callconv(.winapi) w.BOOL;

/// The caller owns the attribute list storage through DeleteProcThreadAttributeList.
pub extern "kernel32" fn InitializeProcThreadAttributeList(
    ?*AttributeList,
    u32,
    u32,
    *usize,
) callconv(.winapi) w.BOOL;
pub extern "kernel32" fn UpdateProcThreadAttribute(
    *AttributeList,
    u32,
    usize,
    *const anyopaque,
    usize,
    ?*anyopaque,
    ?*usize,
) callconv(.winapi) w.BOOL;
pub extern "kernel32" fn DeleteProcThreadAttributeList(*AttributeList) callconv(.winapi) void;

pub extern "kernel32" fn CreatePipe(
    *Handle,
    *Handle,
    ?*const w.SECURITY_ATTRIBUTES,
    u32,
) callconv(.winapi) w.BOOL;
pub extern "kernel32" fn CreateNamedPipeW(
    w.LPCWSTR,
    u32,
    u32,
    u32,
    u32,
    u32,
    u32,
    ?*const w.SECURITY_ATTRIBUTES,
) callconv(.winapi) Handle;
pub extern "kernel32" fn CreateFileW(
    w.LPCWSTR,
    u32,
    u32,
    ?*const w.SECURITY_ATTRIBUTES,
    u32,
    u32,
    ?Handle,
) callconv(.winapi) Handle;
pub extern "kernel32" fn ConnectNamedPipe(Handle, ?*Overlapped) callconv(.winapi) w.BOOL;

pub extern "kernel32" fn CreateEventW(
    ?*const w.SECURITY_ATTRIBUTES,
    w.BOOL,
    w.BOOL,
    ?w.LPCWSTR,
) callconv(.winapi) ?Handle;
pub extern "kernel32" fn SetEvent(Handle) callconv(.winapi) w.BOOL;
pub extern "kernel32" fn ResetEvent(Handle) callconv(.winapi) w.BOOL;
pub extern "kernel32" fn WaitForMultipleObjects(
    u32,
    [*]const Handle,
    w.BOOL,
    u32,
) callconv(.winapi) u32;

pub extern "kernel32" fn ReadFile(Handle, [*]u8, u32, *u32, ?*Overlapped) callconv(.winapi) w.BOOL;
pub extern "kernel32" fn WriteFile(
    Handle,
    [*]const u8,
    u32,
    ?*u32,
    *Overlapped,
) callconv(.winapi) w.BOOL;
pub extern "kernel32" fn GetOverlappedResult(
    Handle,
    *Overlapped,
    *u32,
    w.BOOL,
) callconv(.winapi) w.BOOL;
pub extern "kernel32" fn CancelIoEx(Handle, *Overlapped) callconv(.winapi) w.BOOL;
