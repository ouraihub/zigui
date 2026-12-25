//! Bounded config reads and conflict-checked atomic replacement in the borrowed config directory.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
pub const settings_file = "settings.json";
pub const max_config_bytes = 4 * 1024 * 1024;

/// Reads an optional config file into caller-owned storage. Only a missing file returns null.
pub fn readOptional(
    gpa: Allocator,
    io: Io,
    dir: Io.Dir,
    path: []const u8,
) Io.Dir.ReadFileAllocError!?[]u8 {
    const file = dir.openFile(io, path, .{
        .allow_directory = false,
        .follow_symlinks = false,
        .resolve_beneath = true,
    }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => |other| return other,
    };
    defer file.close(io);
    var reader = file.reader(io, &.{});
    const limit: Io.Limit = .limited(max_config_bytes);
    return reader.interface.allocRemaining(gpa, limit) catch |err| switch (err) {
        error.ReadFailed => return reader.err.?,
        error.OutOfMemory, error.StreamTooLong => |other| return other,
    };
}

/// Replaces the file only if it still matches the bytes used to prepare the patch.
pub fn replace(
    arena: Allocator,
    io: Io,
    dir: Io.Dir,
    path: []const u8,
    before: ?[]const u8,
    patch: []const u8,
) !void {
    var atomic = try dir.createFileAtomic(io, path, .{ .replace = true });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, patch);
    try atomic.file.sync(io);
    // Do not overwrite an edit made while preparing or writing the replacement.
    const current = try readOptional(arena, io, dir, path);
    if (before) |bytes| {
        if (!std.mem.eql(u8, bytes, current orelse return error.SettingsChanged))
            return error.SettingsChanged;
    } else if (current != null) return error.SettingsChanged;
    try atomic.replace(io);
}
