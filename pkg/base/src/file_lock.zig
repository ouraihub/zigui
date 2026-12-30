//! Nonblocking writer exclusion. The caller chooses the lock lifetime and owns the directory.
const std = @import("std");
const Io = std.Io;

/// The caller owns the returned handle. Close it to release; never unlink a live lock.
pub fn acquire(io: Io, dir: Io.Dir, name: []const u8) Io.File.OpenError!Io.File {
    return dir.createFile(io, name, .{
        .truncate = false,
        .lock = .exclusive,
        .lock_nonblocking = true,
        .resolve_beneath = true,
    });
}

test "[integration] a contended lock preserves the existing file and allows reacquisition" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "writer.lock", .data = "original" });
    {
        const owner = try acquire(t.io, tmp.dir, "writer.lock");
        defer owner.close(t.io);
        try t.expectError(error.WouldBlock, acquire(t.io, tmp.dir, "writer.lock"));
    }
    const next = try acquire(t.io, tmp.dir, "writer.lock");
    next.close(t.io);
    var buf: [16]u8 = undefined;
    try t.expectEqualStrings("original", try tmp.dir.readFile(t.io, "writer.lock", &buf));
}
