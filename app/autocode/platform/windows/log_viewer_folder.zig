//! Open only the directory supplied by the log host, not a path from log contents.
const std = @import("std");
const Io = std.Io;

pub fn open(a: std.mem.Allocator, io: Io, dir: Io.Dir) !void {
    var storage: [Io.Dir.max_path_bytes]u8 = undefined;
    const path = storage[0..try dir.realPath(io, &storage)];
    const shell_path = if (std.mem.startsWith(u8, path, "\\\\?\\UNC\\")) blk: {
        storage[6..8].* = .{ '\\', '\\' };
        break :blk storage[6..path.len];
    } else if (std.mem.startsWith(u8, path, "\\\\?\\")) path[4..] else path;
    const wide = try std.unicode.wtf8ToWtf16LeAllocZ(a, shell_path);
    defer a.free(wide);
    const verb = std.unicode.utf8ToUtf16LeStringLiteral("open");
    if (ShellExecuteW(null, verb, wide, null, null, 1) <= 32) return error.OpenLogFolderFailed;
}

extern "shell32" fn ShellExecuteW(?*anyopaque, ?[*:0]const u16, [*:0]const u16, ?[*:0]const u16, ?[*:0]const u16, i32) callconv(.winapi) usize;
