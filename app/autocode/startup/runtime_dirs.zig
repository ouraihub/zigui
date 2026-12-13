//! Portable Autocode storage. Relative CLI overrides still resolve from the caller's cwd.
const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const no_links: Dir.OpenOptions = .{ .follow_symlinks = false };

/// The caller owns the returned directory handle.
pub fn openExeDir(io: Io) (std.process.ExecutablePathError || Dir.OpenError)!Dir {
    var path: [Dir.max_path_bytes]u8 = undefined;
    const len = try std.process.executableDirPath(io, &path);
    return Dir.openDirAbsolute(io, path[0..len], .{});
}

/// Opens or creates a direct child of the executable directory, without following links.
pub fn openChild(io: Io, exe_dir: Dir, name: []const u8) Dir.CreateDirPathOpenError!Dir {
    const dir = try exe_dir.createDirPathOpen(io, name, .{ .open_options = no_links });
    errdefer dir.close(io);
    if ((try dir.stat(io)).kind != .directory) return error.NotDir;
    return dir;
}

/// Uses an existing explicit config directory, or creates the portable `data` directory.
pub fn openConfig(io: Io, exe_dir: Dir, override: ?[]const u8) Dir.CreateDirPathOpenError!Dir {
    if (override) |path| {
        const dir = try Dir.cwd().openDir(io, path, no_links);
        errdefer dir.close(io);
        if ((try dir.stat(io)).kind != .directory) return error.NotDir;
        return dir;
    }
    return openChild(io, exe_dir, "data");
}
