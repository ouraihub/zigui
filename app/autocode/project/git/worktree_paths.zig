//! Resolve worktree pointers without collapsing unchecked path components.
const std = @import("std");
const builtin = @import("builtin");
const editor_file = @import("../editor_file.zig");
const links = @import("../links.zig");
const Io = std.Io;
const Dir = Io.Dir;
const eql = std.mem.eql;

pub const max_path = 4096;
pub const PathBuffer = [max_path]u8;
const anchor_len = if (builtin.os.tag == .windows) 3 else 1;

pub fn parent(path: []const u8) []const u8 {
    return path[0..@max(anchor_len, std.mem.lastIndexOfScalar(u8, path, '/') orelse unreachable)];
}

// Return one absolute spelling, with forward slashes and a normalized drive letter.
// Conventional relative pointers step up first, then down. Don't collapse a descent
// across `..`: that would silently bypass checking that component for a symlink.
pub fn resolve(base: ?[]const u8, input: []const u8, buffer: *PathBuffer) ![]const u8 {
    // Accept extended DOS spelling for the selected root, never for metadata pointers.
    const text = if (builtin.os.tag == .windows and base == null and std.mem.startsWith(u8, input, "\\\\?\\")) input[4..] else input;
    if (text.len == 0 or text.len > buffer.len) return error.InvalidPath;
    var rest = text;
    var len: usize = anchor_len;
    var descended = false;
    if (builtin.os.tag == .windows and Dir.path.getWin32PathType(u8, text) == .drive_absolute and std.ascii.isAlphabetic(text[0])) {
        buffer[0..3].* = .{ std.ascii.toUpper(text[0]), ':', '/' };
        rest = text[3..];
        descended = true;
    } else if (builtin.os.tag != .windows and text[0] == '/' and !std.mem.startsWith(u8, text, "//")) {
        buffer[0] = '/';
        rest = text[1..];
        descended = true;
    } else {
        if (std.mem.indexOfScalar(u8, links.separators, text[0]) != null) return error.InvalidPath;
        const relative_to = base orelse return error.InvalidPath;
        @memcpy(buffer[0..relative_to.len], relative_to);
        len = relative_to.len;
    }
    var parts = std.mem.tokenizeAny(u8, rest, links.separators);
    var depth: usize = 0;
    while (parts.next()) |part| {
        depth += 1;
        if (depth > links.max_depth) return error.InvalidPath;
        if (eql(u8, part, ".")) continue;
        if (eql(u8, part, "..")) {
            if (descended or len == anchor_len) return error.InvalidPath;
            len = parent(buffer[0..len]).len;
            continue;
        }
        if (len + @intFromBool(len != anchor_len) + part.len > buffer.len) return error.InvalidPath;
        if (len != anchor_len) {
            buffer[len] = '/';
            len += 1;
        }
        @memcpy(buffer[len..][0..part.len], part);
        len += part.len;
        descended = true;
    }
    const path = buffer[0..len];
    if (!editor_file.validRoot(path) or std.mem.count(u8, path, "/") > links.max_depth) return error.InvalidPath;
    if (builtin.os.tag == .windows) {
        const drive: [3:0]u16 = .{ path[0], ':', '\\' };
        switch (GetDriveTypeW(&drive)) {
            2, 3, 5, 6 => {}, // Removable, fixed, optical, and RAM disks (not mapped drives).
            else => return error.InvalidPath,
        }
    }
    return path;
}

extern "kernel32" fn GetDriveTypeW([*:0]const u16) callconv(.winapi) u32;

pub fn openLocal(io: Io, path: []const u8) !Dir {
    const anchor = if (builtin.os.tag == .windows) [3]u8{ path[0], ':', '\\' } else undefined;
    var dir = try openDir(io, .cwd(), if (builtin.os.tag == .windows) &anchor else "/", false);
    errdefer dir.close(io);
    var parts = std.mem.splitScalar(u8, path[anchor_len..], '/');
    while (parts.next()) |part| {
        if (part.len == 0) break; // The volume root itself.
        const next = try openDir(io, dir, part, false);
        dir.close(io);
        dir = next;
    }
    return dir;
}

pub fn openDir(io: Io, dir: Dir, name: []const u8, iterate: bool) !Dir {
    return (try links.Directory.open(io, dir, name, iterate)).dir;
}
