//! Win32 directory notifications. The OVERLAPPED and its buffer must survive completion.
const w = @import("std").os.windows;
const Handle = w.HANDLE;

pub const Overlapped = extern struct {
    internal: usize = 0,
    internal_high: usize = 0,
    offset: u64 align(@alignOf(usize)) = 0,
    event: Handle,
};

pub extern "kernel32" fn CreateFileW(
    [*:0]const u16,
    u32,
    u32,
    ?*anyopaque,
    u32,
    u32,
    ?Handle,
) callconv(.winapi) Handle;

pub const FileId = extern struct { volume: u64, id: [16]u8 };
pub extern "kernel32" fn GetFileInformationByHandleEx(
    Handle,
    u32,
    *FileId,
    u32,
) callconv(.winapi) i32;
pub extern "kernel32" fn CreateEventW(?*anyopaque, i32, i32, ?[*:0]const u16) callconv(.winapi) ?Handle;
pub extern "kernel32" fn SetEvent(Handle) callconv(.winapi) i32;
pub extern "kernel32" fn ResetEvent(Handle) callconv(.winapi) i32;
pub extern "kernel32" fn WaitForMultipleObjects(u32, [*]const Handle, i32, u32) callconv(.winapi) u32;
pub extern "kernel32" fn ReadDirectoryChangesW(
    Handle,
    [*]u8,
    u32,
    i32,
    u32,
    ?*u32,
    *Overlapped,
    ?*anyopaque,
) callconv(.winapi) i32;
pub extern "kernel32" fn CancelIoEx(Handle, *Overlapped) callconv(.winapi) i32;
pub extern "kernel32" fn GetOverlappedResult(Handle, *Overlapped, *u32, i32) callconv(.winapi) i32;
pub extern "kernel32" fn GetLastError() callconv(.winapi) u32;
