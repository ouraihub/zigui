//! Win32 process APIs not provided by std. Handle creation returns caller-owned handles.
//! Attribute values are borrowed until DeleteProcThreadAttributeList; sizes are in bytes.
const w = @import("std").os.windows;

pub const AttributeList = opaque {};
pub const StartupInfoEx = extern struct {
    startup: w.STARTUPINFOW,
    attributes: *AttributeList,
};

pub const ExtendedLimitInformation = extern struct {
    basic: extern struct {
        per_process_user_time: i64,
        per_job_user_time: i64,
        limit_flags: u32,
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

pub const handle_flag_inherit = 0x00000001;
pub const job_object_extended_limit_information = 9;
pub const job_object_limit_kill_on_job_close = 0x00002000;
pub const proc_thread_attribute_handle_list = 0x00020002;
pub const proc_thread_attribute_job_list = 0x0002000D;
pub const infinite = 0xFFFFFFFF;
pub const wait_object_0 = 0;
pub const wait_timeout = 258;

pub extern "kernel32" fn CreatePipe(
    read: *w.HANDLE,
    write: *w.HANDLE,
    security: ?*const w.SECURITY_ATTRIBUTES,
    size: u32,
) callconv(.winapi) w.BOOL;
pub extern "kernel32" fn SetHandleInformation(
    w.HANDLE,
    mask: u32,
    flags: u32,
) callconv(.winapi) w.BOOL;

pub extern "kernel32" fn CreateJobObjectW(
    security: ?*const w.SECURITY_ATTRIBUTES,
    name: ?w.LPCWSTR,
) callconv(.winapi) ?w.HANDLE;
pub extern "kernel32" fn SetInformationJobObject(
    w.HANDLE,
    class: u32,
    info: *const anyopaque,
    len: u32,
) callconv(.winapi) w.BOOL;

pub extern "kernel32" fn InitializeProcThreadAttributeList(
    ?*AttributeList,
    count: u32,
    flags: u32,
    size: *usize,
) callconv(.winapi) w.BOOL;
pub extern "kernel32" fn UpdateProcThreadAttribute(
    *AttributeList,
    flags: u32,
    attr: usize,
    value: *const anyopaque,
    size: usize,
    previous: ?*anyopaque,
    previous_size: ?*usize,
) callconv(.winapi) w.BOOL;
pub extern "kernel32" fn DeleteProcThreadAttributeList(*AttributeList) callconv(.winapi) void;

pub extern "kernel32" fn WaitForSingleObject(w.HANDLE, timeout_ms: u32) callconv(.winapi) u32;
pub extern "kernel32" fn GetExitCodeProcess(w.HANDLE, code: *u32) callconv(.winapi) w.BOOL;
pub extern "kernel32" fn GetProcessId(w.HANDLE) callconv(.winapi) u32;
pub extern "kernel32" fn OpenProcess(access: u32, inherit: w.BOOL, pid: u32) callconv(.winapi) ?w.HANDLE;
pub extern "kernel32" fn IsProcessInJob(w.HANDLE, w.HANDLE, *w.BOOL) callconv(.winapi) w.BOOL;
