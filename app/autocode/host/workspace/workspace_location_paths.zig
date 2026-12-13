//! Canonical workspace target resolution and path validation.
const std = @import("std");
const Kind = @import("autocode_shell").Shell.OpenKind;
const Options = @import("../../startup/startup_cli.zig").Options;
const path = std.Io.Dir.path;
pub const Target = struct {
    kind: Kind,
    path: []u8,

    pub fn deinit(self: Target, gpa: std.mem.Allocator) void {
        gpa.free(self.path);
    }
};

pub fn startupTarget(gpa: std.mem.Allocator, io: std.Io, options: Options) !?Target {
    const location = options.openPath() orelse return null;
    return try resolve(gpa, io, if (options.workspace != null) .folder else null, location);
}

pub fn resolve(gpa: std.mem.Allocator, io: std.Io, kind: ?Kind, location: []const u8) !Target {
    const Dir = std.Io.Dir;
    if (!validPath(location)) return error.InvalidLocation;
    const file = try Dir.cwd().openFile(io, location, .{ .follow_symlinks = false });
    defer file.close(io);
    var storage: [Dir.max_path_bytes]u8 = undefined;
    const actual: Kind = switch ((try file.stat(io)).kind) {
        .directory => .folder,
        .file => .file,
        else => return error.InvalidLocation,
    };
    if (kind != null and actual != kind.?) return error.InvalidLocation;
    const canonical = storage[0..try finalPath(file.handle, &storage)];
    if (!absolutePath(canonical) or !validPath(canonical)) return error.InvalidLocation;
    return .{ .kind = actual, .path = try gpa.dupe(u8, canonical) };
}

pub fn validPath(location: []const u8) bool {
    if (location.len == 0 or location.len > std.Io.Dir.max_path_bytes or
        !std.unicode.utf8ValidateSlice(location) or
        std.mem.indexOfAny(u8, location, "\x00\r\n\"*?|<>") != null) return false;
    switch (path.getWin32PathType(u8, location)) {
        .drive_absolute => if (!std.ascii.isAlphabetic(location[0]) or std.mem.indexOfScalar(u8, location[2..], ':') != null) return false,
        .drive_relative, .root_local_device, .local_device => return false,
        else => if (std.mem.indexOfScalar(u8, location, ':') != null) return false,
    }
    return true;
}

pub fn absolutePath(location: []const u8) bool {
    return switch (path.getWin32PathType(u8, location)) {
        .drive_absolute, .unc_absolute => true,
        else => false,
    };
}

// Win32's normalized name expands 8.3 aliases. Strip the long-path prefix from the
// returned drive/UNC name; std.Io already handles long paths at the filesystem boundary.
pub fn finalPath(file_handle: std.os.windows.HANDLE, out: []u8) !usize {
    var wide: [std.os.windows.PATH_MAX_WIDE]u16 = undefined;
    const len = GetFinalPathNameByHandleW(file_handle, &wide, wide.len, 0);
    if (len == 0 or len >= wide.len) return error.InvalidLocation;
    const unc = std.unicode.utf8ToUtf16LeStringLiteral("\\\\?\\UNC\\");
    const dos = std.unicode.utf8ToUtf16LeStringLiteral("\\\\?\\");
    var start: usize = 0;
    if (std.mem.startsWith(u16, wide[0..len], unc)) {
        start = unc.len - 2;
        wide[start..][0..2].* = .{ '\\', '\\' };
    } else if (std.mem.startsWith(u16, wide[0..len], dos)) start = dos.len;
    if (std.unicode.calcWtf8Len(wide[start..len]) > out.len) return error.InvalidLocation;
    return std.unicode.utf16LeToUtf8(out, wide[start..len]);
}

extern "kernel32" fn GetFinalPathNameByHandleW(std.os.windows.HANDLE, [*]u16, u32, u32) callconv(.winapi) u32;

pub fn within(root: []const u8, file: []const u8) ?[]const u8 {
    const prefix = std.mem.trimEnd(u8, root, "/\\");
    if (file.len <= prefix.len + 1 or !path.isSep(file[prefix.len])) return null;
    for (prefix, file[0..prefix.len]) |a, b| {
        if (a != b and !(path.isSep(a) and path.isSep(b))) return null;
    }
    return file[prefix.len + 1 ..];
}
