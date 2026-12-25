//! Process-wide snapshots, only in the standalone Windows acceptance runner.
const std = @import("std");
const win = std.os.windows;
const Memory = extern struct {
    size: u32 = @sizeOf(Memory),
    page_faults: u32 = 0,
    peak: usize = 0,
    rss: usize = 0,
    other: [6]usize = @splat(0),
};
const ThreadEntry = extern struct {
    size: u32 = @sizeOf(ThreadEntry),
    usage: u32 = 0,
    id: u32 = 0,
    owner: u32 = 0,
    other: [3]u32 = @splat(0),
};
extern "kernel32" fn K32GetProcessMemoryInfo(win.HANDLE, *Memory, u32) callconv(.winapi) i32;
extern "kernel32" fn CreateToolhelp32Snapshot(u32, u32) callconv(.winapi) win.HANDLE;
extern "kernel32" fn Thread32First(win.HANDLE, *ThreadEntry) callconv(.winapi) i32;
extern "kernel32" fn Thread32Next(win.HANDLE, *ThreadEntry) callconv(.winapi) i32;

pub const Sample = struct { rss: usize, threads: usize };

pub fn sample() !?Sample {
    if (@import("builtin").os.tag != .windows) return null;
    var mem: Memory = .{};
    if (K32GetProcessMemoryInfo(win.GetCurrentProcess(), &mem, mem.size) == 0) return error.MemorySnapshot;
    const snapshot = CreateToolhelp32Snapshot(4, 0); // TH32CS_SNAPTHREAD
    if (snapshot == win.INVALID_HANDLE_VALUE) return error.ThreadSnapshot;
    defer win.CloseHandle(snapshot);
    var thread: ThreadEntry = .{};
    if (Thread32First(snapshot, &thread) == 0) return error.ThreadSnapshot;
    var count: usize = 0;
    while (true) {
        if (thread.owner == win.GetCurrentProcessId()) count += 1;
        thread.size = @sizeOf(ThreadEntry);
        if (Thread32Next(snapshot, &thread) == 0) break;
    }
    if (count == 0) return error.ThreadSnapshot;
    return .{ .rss = mem.rss, .threads = count };
}
