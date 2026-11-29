//! Shared path and file checks for confirmed global removal.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;
const path = std.fs.path;
const mem = std.mem;

pub fn exists(io: Io, file: []const u8) !bool {
    _ = Dir.cwd().statFile(io, file, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

pub fn absolute(p: []const u8) bool {
    if (mem.findAny(u8, p, "\x00\r\n") != null) return false;
    if (builtin.os.tag != .windows) return path.isAbsolute(p);
    // No rooted-but-drive-relative paths, DOS devices, or alternate data streams.
    return switch (path.getWin32PathType(u8, p)) {
        .drive_absolute => std.ascii.isAlphabetic(p[0]) and mem.findScalar(u8, p[2..], ':') == null,
        .unc_absolute => mem.findScalar(u8, p, ':') == null,
        else => false,
    };
}

pub fn equalPath(a: []const u8, b: []const u8) bool {
    // Compare canonical spellings exactly (Windows can host case-sensitive directories).
    return mem.eql(u8, a, b);
}

pub fn sameName(a: []const u8, b: []const u8) bool {
    return if (builtin.os.tag == .windows) std.ascii.eqlIgnoreCase(a, b) else mem.eql(u8, a, b);
}

pub fn inside(child: []const u8, parent: []const u8) bool {
    return child.len > parent.len and equalPath(child[0..parent.len], parent) and path.isSep(child[parent.len]);
}

pub fn requireFile(io: Io, file: []const u8) !void {
    if (!absolute(file) or (try Dir.cwd().statFile(io, file, .{})).kind != .file) return error.UnverifiedInstallation;
}

pub fn canonicalFile(a: Allocator, io: Io, file: []const u8) ![]const u8 {
    try requireFile(io, file);
    return Dir.realPathFileAbsoluteAlloc(io, file, a);
}

pub fn isJs(file: []const u8) bool {
    const ext = path.extension(file);
    return sameName(ext, ".js") or sameName(ext, ".cjs") or sameName(ext, ".mjs");
}
