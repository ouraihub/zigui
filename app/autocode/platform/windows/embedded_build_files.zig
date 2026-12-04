//! Native file pins and private Keil log storage for embedded_build.zig.
const std = @import("std");
const w = std.os.windows;
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;

pub const separators = "/\\";
pub const log_name = "build.log";

pub fn component(name: []const u8) bool {
    if (name.len == 0 or name[name.len - 1] == '.' or name[name.len - 1] == ' ' or
        std.mem.indexOfAny(u8, name, "<>:\"/\\|?*") != null) return false;
    for (name) |byte| if (byte < 32 or byte == 127) return false;
    // The child receives regular Win32 spelling, not the extended syntax used for pins.
    const stem = std.mem.trimEnd(u8, name[0 .. std.mem.indexOfScalar(u8, name, '.') orelse name.len], " ");
    for ([_][]const u8{ "CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$" }) |device|
        if (std.ascii.eqlIgnoreCase(stem, device)) return false;
    if (stem.len >= 4 and (std.ascii.eqlIgnoreCase(stem[0..3], "COM") or std.ascii.eqlIgnoreCase(stem[0..3], "LPT"))) {
        const unit = stem[3..];
        if ((unit.len == 1 and std.ascii.isDigit(unit[0])) or std.mem.eql(u8, unit, "¹") or
            std.mem.eql(u8, unit, "²") or std.mem.eql(u8, unit, "³")) return false;
    }
    return std.unicode.utf8ValidateSlice(name);
}

pub fn absolute(path: []const u8) bool {
    if (path.len < 3 or !std.ascii.isAlphabetic(path[0]) or path[1] != ':' or
        std.mem.indexOfScalar(u8, separators, path[2]) == null) return false;
    var parts = std.mem.splitAny(u8, std.mem.trimEnd(u8, path[3..], separators), separators);
    if (parts.buffer.len == 0) return true;
    while (parts.next()) |part| if (!component(part)) return false;
    return true;
}

pub fn within(root: []const u8, path: []const u8) bool {
    var base = std.mem.tokenizeAny(u8, root, separators);
    var candidate = std.mem.tokenizeAny(u8, path, separators);
    while (base.next()) |part| {
        if (!w.eqlIgnoreCaseWtf8(part, candidate.next() orelse return false)) return false;
    }
    return true;
}

const FileInfo = extern struct {
    attributes: w.FILE.ATTRIBUTE,
    creation: w.FILETIME,
    access: w.FILETIME,
    write: w.FILETIME,
    volume: u32,
    size_high: u32,
    size_low: u32,
    links: u32,
    index_high: u32,
    index_low: u32,
};

pub fn identity(handle: w.HANDLE) !u96 {
    const info = try fileInfo(handle);
    return (@as(u96, info.volume) << 64) | (@as(u96, info.index_high) << 32) | info.index_low;
}

fn fileInfo(handle: w.HANDLE) !FileInfo {
    var info: FileInfo = undefined;
    if (!GetFileInformationByHandle(handle, &info).toBool()) return error.InvalidFile;
    return info;
}

pub fn singleLink(handle: w.HANDLE) !void {
    if ((try fileInfo(handle)).links != 1) return error.InvalidExecutable;
}

pub fn asFile(handle: w.HANDLE) Io.File {
    return .{ .handle = handle, .flags = .{ .nonblocking = false } };
}

pub fn canonical(a: Allocator, handle: w.HANDLE) ![]u8 {
    var wide: [w.PATH_MAX_WIDE]u16 = undefined;
    const len = GetFinalPathNameByHandleW(handle, &wide, wide.len, 0);
    if (len < 7 or len >= wide.len or !std.mem.startsWith(u16, wide[0..len], &.{ '\\', '\\', '?', '\\' }))
        return error.InvalidPath;
    const path = try std.unicode.utf16LeToUtf8Alloc(a, wide[4..len]);
    errdefer a.free(path);
    if (!absolute(path)) return error.InvalidPath;
    return path;
}

fn nativePath(a: Allocator, path: []const u8) ![:0]u16 {
    if (!absolute(path)) return error.InvalidPath;
    const prefixed = try std.mem.concat(a, u8, &.{ "\\\\?\\", path });
    defer a.free(prefixed);
    std.mem.replaceScalar(u8, prefixed, '/', '\\');
    return std.unicode.utf8ToUtf16LeAllocZ(a, prefixed);
}

fn open(wide: [*:0]const u16, directory: bool, follow: bool) !w.HANDLE {
    const handle = CreateFileW(wide, if (directory) 0x80 else 0x80000000, if (directory) 3 else 1,
        null, 3, 0x02000000 | (if (follow) @as(u32, 0) else 0x00200000), null);
    if (handle == w.INVALID_HANDLE_VALUE) return switch (w.GetLastError()) {
        .FILE_NOT_FOUND, .PATH_NOT_FOUND => error.FileNotFound,
        .SHARING_VIOLATION => error.FileBusy,
        else => error.InvalidPath,
    };
    errdefer w.CloseHandle(handle);
    const info = try fileInfo(handle);
    if (info.attributes.DIRECTORY != directory or (!follow and info.attributes.REPARSE_POINT) or
        GetFileType(handle) != 1) return error.InvalidFile;
    return handle;
}

/// Resolve a tool or system temp alias; only the resulting, separately pinned path is used.
pub fn resolve(a: Allocator, path: []const u8, directory: bool) ![]u8 {
    const wide = try nativePath(a, path);
    defer a.free(wide);
    const handle = try open(wide, directory, true);
    defer w.CloseHandle(handle);
    return canonical(a, handle);
}

/// No intermediate or final reparse points. Retaining every ancestor denies rename/delete;
/// the file pin also denies writes so the reviewed file stays stable while the tool opens it.
pub const Pin = struct {
    handles: std.ArrayList(w.HANDLE) = .empty,
    root: ?w.HANDLE = null,

    pub fn init(a: Allocator, path: []const u8, directory: bool, root_len: ?usize) !Pin {
        const wide = try nativePath(a, path);
        defer a.free(wide);
        var pin: Pin = .{};
        errdefer pin.deinit(a);
        // The native prefix and drive root are seven UTF-16 code units.
        const root_at = if (root_len) |len| 4 + try std.unicode.calcUtf16LeLen(path[0..len]) else null;
        var end: usize = 7;
        while (true) {
            // The drive itself must be opened with its trailing slash.
            const saved = wide[end];
            wide[end] = 0;
            try pin.handles.ensureUnusedCapacity(a, 1);
            const opened = try open(wide, directory or end < wide.len, false);
            pin.handles.appendAssumeCapacity(opened);
            if (end == root_at) pin.root = opened;
            if (end == wide.len) return pin;
            wide[end] = saved;
            if (end != 7) end += 1;
            while (end < wide.len and wide[end] != '\\') : (end += 1) {}
        }
    }

    pub fn handle(self: Pin) w.HANDLE {
        return self.handles.items[self.handles.items.len - 1];
    }

    pub fn deinit(self: *Pin, a: Allocator) void {
        while (self.handles.pop()) |item| w.CloseHandle(item);
        self.handles.deinit(a);
    }
};

pub const Temp = struct {
    parent: Pin,
    dir: Dir,
    name: []const u8,
    log: []const u8,

    pub fn init(a: Allocator, io: Io, root: []const u8) !Temp {
        var wide: [w.PATH_MAX_WIDE]u16 = undefined;
        const len = GetTempPathW(wide.len, &wide);
        if (len == 0 or len >= wide.len) return error.TempUnavailable;
        const raw = try std.unicode.utf16LeToUtf8Alloc(a, wide[0..len]);
        const base = std.mem.trimEnd(u8, raw, separators);
        const path = try resolve(a, if (base.len == 2) raw[0..3] else base, true);
        if (within(root, path)) return error.TempUnavailable;
        var parent = try Pin.init(a, path, true, null);
        errdefer parent.deinit(a);
        const parent_dir: Dir = .{ .handle = parent.handle() };
        var nonce: [16]u8 = undefined;
        try io.randomSecure(&nonce);
        const name = try std.fmt.allocPrint(a, "autocode-build-{s}", .{&std.fmt.bytesToHex(nonce, .lower)});
        const dir_path = try Dir.path.join(a, &.{ path, name });
        const log = try Dir.path.join(a, &.{ dir_path, log_name });
        const native = try nativePath(a, dir_path);
        defer a.free(native);
        var descriptor: ?*anyopaque = null;
        // Protect the DACL from the parent; restrict the directory and its children to the owner.
        if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(std.unicode.utf8ToUtf16LeStringLiteral("D:P(A;OICI;GA;;;OW)"), 1, &descriptor, null).toBool())
            return error.TempUnavailable;
        defer _ = LocalFree(descriptor);
        var attr: w.SECURITY_ATTRIBUTES = .{ .nLength = @sizeOf(w.SECURITY_ATTRIBUTES), .lpSecurityDescriptor = descriptor, .bInheritHandle = .FALSE };
        if (!CreateDirectoryW(native, &attr).toBool()) return error.TempUnavailable;
        errdefer parent_dir.deleteDir(io, name) catch {};
        return .{ .parent = parent, .dir = .{ .handle = try open(native, true, false) }, .name = name, .log = log };
    }

    pub fn openLog(self: Temp, a: Allocator) !Io.File {
        const wide = try nativePath(a, self.log);
        defer a.free(wide);
        return asFile(try open(wide, false, false));
    }

    pub fn deinit(self: *Temp, a: Allocator, io: Io) void {
        self.dir.deleteFile(io, log_name) catch {};
        self.dir.close(io);
        const parent: Dir = .{ .handle = self.parent.handle() };
        parent.deleteDir(io, self.name) catch {};
        self.parent.deinit(a);
    }
};

extern "kernel32" fn CreateFileW(w.LPCWSTR, u32, u32, ?*const w.SECURITY_ATTRIBUTES, u32, u32, ?w.HANDLE) callconv(.winapi) w.HANDLE;
extern "kernel32" fn GetFileInformationByHandle(w.HANDLE, *FileInfo) callconv(.winapi) w.BOOL;
extern "kernel32" fn GetFileType(w.HANDLE) callconv(.winapi) u32;
extern "kernel32" fn GetFinalPathNameByHandleW(w.HANDLE, [*]u16, u32, u32) callconv(.winapi) u32;
extern "kernel32" fn GetTempPathW(u32, [*]u16) callconv(.winapi) u32;
extern "kernel32" fn CreateDirectoryW(w.LPCWSTR, *const w.SECURITY_ATTRIBUTES) callconv(.winapi) w.BOOL;
extern "kernel32" fn LocalFree(?*anyopaque) callconv(.winapi) ?*anyopaque;
extern "advapi32" fn ConvertStringSecurityDescriptorToSecurityDescriptorW(w.LPCWSTR, u32, *?*anyopaque, ?*u32) callconv(.winapi) w.BOOL;
