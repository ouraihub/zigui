//! Discovers local executables and revalidates the explicitly selected process.
const std = @import("std");
const paths = @import("../build/files.zig");
const uri = @import("../../../lsp/protocol/uri.zig");
const w = std.os.windows;
const Io = std.Io;
const A = std.mem.Allocator;

pub const Entry = struct { pid: u32, creation_time: u64, path: []const u8 };
const max_pids = 8192;

pub const Selection = struct {
    entry: Entry,
    handle: w.HANDLE,

    pub fn deinit(self: *Selection, a: A) void {
        w.CloseHandle(self.handle);
        a.free(self.entry.path);
        self.* = undefined;
    }

    pub fn recheck(self: Selection, a: A, io: Io, root: []const u8, inode: Io.File.INode) !void {
        const trusted = try pinRoot(io, root, inode);
        defer trusted.close(io);
        const actual = try inspect(a, self.entry.pid, self.handle);
        defer a.free(actual.path);
        if (actual.creation_time != self.entry.creation_time or !std.mem.eql(u8, actual.path, self.entry.path))
            return error.DebugTargetChanged;
    }
};

pub fn freeList(a: A, entries: []Entry) void {
    for (entries) |entry| a.free(entry.path);
    a.free(entries);
}

/// Read-only enumeration. Do not open executable files until a process is selected.
pub fn list(a: A) ![]Entry {
    var pids: [max_pids]u32 = undefined;
    var used: u32 = 0;
    if (!K32EnumProcesses(&pids, @sizeOf(@TypeOf(pids)), &used).toBool()) return error.ProcessListUnavailable;
    const count = @min(pids.len, used / @sizeOf(u32));
    var results: std.ArrayList(Entry) = .empty;
    errdefer {
        for (results.items) |entry| a.free(entry.path);
        results.deinit(a);
    }
    for (pids[0..count]) |pid| {
        const handle = open(pid) catch continue;
        defer w.CloseHandle(handle);
        const entry = inspect(a, pid, handle) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => continue,
        };
        errdefer a.free(entry.path);
        try results.append(a, entry);
    }
    return results.toOwnedSlice(a);
}

pub fn select(a: A, io: Io, root: []const u8, inode: Io.File.INode, entry: Entry) !Selection {
    const handle = try open(entry.pid);
    errdefer w.CloseHandle(handle);
    const selection: Selection = .{ .entry = entry, .handle = handle };
    try selection.recheck(a, io, root, inode);
    return .{ .handle = handle, .entry = .{ .pid = entry.pid, .creation_time = entry.creation_time, .path = try a.dupe(u8, entry.path) } };
}

/// Display metadata only. The caller must have admitted this row to the workspace picker.
pub fn commandLine(a: A, entry: Entry) A.Error!?[]u8 {
    const handle = open(entry.pid) catch return null;
    defer w.CloseHandle(handle);
    if (creationTime(handle) != entry.creation_time) return null;

    // Query the OS snapshot, not the target's address space. Long or inaccessible
    // command lines fall back to the executable path in the picker.
    var storage: [4096]u8 align(@alignOf(w.UNICODE_STRING)) = undefined;
    var used: u32 = 0;
    if (w.ntdll.NtQueryInformationProcess(handle, .CommandLineInformation, &storage, storage.len, &used) != .SUCCESS or
        used < @sizeOf(w.UNICODE_STRING) or used > storage.len) return null;
    const result: *const w.UNICODE_STRING = @ptrCast(&storage);
    const address = @intFromPtr(result.Buffer orelse return null);
    const base = @intFromPtr(&storage);
    if (address < base + @sizeOf(w.UNICODE_STRING) or address > base + used or address % @alignOf(u16) != 0 or
        result.Length == 0 or result.Length % 2 != 0 or result.Length > base + used - address) return null;
    const command = std.unicode.utf16LeToUtf8Alloc(a, result.slice()) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    for (command) |*byte| if (byte.* < 32 or byte.* == 127) {
        byte.* = ' ';
    };
    return command;
}

pub fn pinRoot(io: Io, root: []const u8, inode: Io.File.INode) !Io.Dir {
    const dir = try Io.Dir.openDirAbsolute(io, root, .{ .follow_symlinks = false });
    errdefer dir.close(io);
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const info = try dir.stat(io);
    if (info.kind != .directory or info.inode != inode or !std.mem.eql(u8, root, buffer[0..try dir.realPath(io, &buffer)]))
        return error.WorkspaceChanged;
    return dir;
}

fn open(pid: u32) !w.HANDLE {
    if (pid == 0 or pid > std.math.maxInt(i32) or pid == w.GetCurrentProcessId()) return error.DebugTargetChanged;
    // SYNCHRONIZE plus PROCESS_QUERY_LIMITED_INFORMATION; never enable SeDebugPrivilege.
    return OpenProcess(0x00101000, .FALSE, pid) orelse error.DebugTargetChanged;
}

fn inspect(a: A, pid: u32, handle: w.HANDLE) !Entry {
    if (GetProcessId(handle) != pid or WaitForSingleObject(handle, 0) != 258) return error.DebugTargetChanged;
    var wide: [w.PATH_MAX_WIDE]u16 = undefined;
    var len: u32 = wide.len;
    if (!QueryFullProcessImageNameW(handle, 0, &wide, &len).toBool()) return error.DebugTargetChanged;
    const image = std.unicode.utf16LeToUtf8Alloc(a, wide[0..len]) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.DebugTargetChanged,
    };
    errdefer a.free(image);
    const path = uri.localPath(image) orelse return error.DebugTargetChanged;
    if (path.len != image.len or !std.ascii.endsWithIgnoreCase(path, ".exe")) return error.DebugTargetChanged;
    const created = creationTime(handle) orelse return error.DebugTargetChanged;
    return .{ .pid = pid, .creation_time = created, .path = image };
}

fn creationTime(handle: w.HANDLE) ?u64 {
    var creation: w.FILETIME = undefined;
    var exit: w.FILETIME = undefined;
    var kernel: w.FILETIME = undefined;
    var user: w.FILETIME = undefined;
    if (!GetProcessTimes(handle, &creation, &exit, &kernel, &user).toBool() or
        WaitForSingleObject(handle, 0) != 258) return null;
    return (@as(u64, creation.dwHighDateTime) << 32) | creation.dwLowDateTime;
}

pub fn pinWithin(a: A, root: []const u8, root_id: u96, path: []const u8, directory: bool) !paths.Pin {
    const len = std.mem.trimEnd(u8, root, "\\").len;
    if (path.len <= len or path[len] != '\\' or !w.eqlIgnoreCaseWtf8(root[0..len], path[0..len])) return error.DebugTargetChanged;
    var pin = try paths.Pin.init(a, path, directory, @max(len, 3));
    errdefer pin.deinit(a);
    if (try paths.identity(pin.root orelse return error.WorkspaceChanged) != root_id) return error.WorkspaceChanged;
    return pin;
}

// Read only the on-disk PE headers, not modules or memory from a running process.
/// The native adapters do not support CLR executable images.
pub fn nativeImage(file: Io.File, io: Io) bool {
    var dos: [64]u8 = undefined;
    if ((file.readPositionalAll(io, &dos, 0) catch return false) != dos.len or !std.mem.eql(u8, dos[0..2], "MZ")) return false;
    var pe: [24]u8 = undefined;
    const offset = std.mem.readInt(u32, dos[60..64], .little);
    if ((file.readPositionalAll(io, &pe, offset) catch return false) != pe.len or !std.mem.eql(u8, pe[0..4], "PE\x00\x00")) return false;
    var optional: [232]u8 = undefined;
    const size = @min(optional.len, std.mem.readInt(u16, pe[20..22], .little));
    if (size < 2 or (file.readPositionalAll(io, optional[0..size], @as(u64, offset) + pe.len) catch return false) != size) return false;
    const directories: usize = switch (std.mem.readInt(u16, optional[0..2], .little)) {
        0x10b => 96,
        0x20b => 112,
        else => return false,
    };
    if (size < directories) return false;
    if (std.mem.readInt(u32, optional[directories - 4 ..][0..4], .little) <= 14) return true;
    const clr = directories + 14 * 8;
    return size >= clr + 8 and std.mem.readInt(u64, optional[clr..][0..8], .little) == 0;
}

extern "kernel32" fn K32EnumProcesses([*]u32, u32, *u32) callconv(.winapi) w.BOOL;
extern "kernel32" fn OpenProcess(u32, w.BOOL, u32) callconv(.winapi) ?w.HANDLE;
extern "kernel32" fn GetProcessId(w.HANDLE) callconv(.winapi) u32;
extern "kernel32" fn QueryFullProcessImageNameW(w.HANDLE, u32, [*]u16, *u32) callconv(.winapi) w.BOOL;
extern "kernel32" fn GetProcessTimes(w.HANDLE, *w.FILETIME, *w.FILETIME, *w.FILETIME, *w.FILETIME) callconv(.winapi) w.BOOL;
extern "kernel32" fn WaitForSingleObject(w.HANDLE, u32) callconv(.winapi) u32;
