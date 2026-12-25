//! Launch policy for local, user-approved language servers. Never invokes a shell.
const std = @import("std");
const uri = @import("../protocol/uri.zig");
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;
const Map = std.process.Environ.Map;
const Sha256 = std.crypto.hash.sha2.Sha256;
const w = std.os.windows;
pub const Digest = [Sha256.digest_length]u8;

/// Host environment and directories borrowed by language and debugger launches.
pub const Runtime = struct {
    env: *const std.process.Environ.Map,
    config: Dir,
    exe: Dir,
};

pub const Candidate = struct {
    path: []const u8,
    sha256: Digest,
};

/// All paths are arena-owned. Package executables are never launch candidates.
pub fn resolve(arena: Allocator, io: Io, env: *const Map, config: Dir, exe: Dir, command: []const u8) !Candidate {
    var path_buf: [Dir.max_path_bytes]u8 = undefined;
    const config_path = path_buf[0..try config.realPath(io, &path_buf)];
    var exe_buf: [Dir.max_path_bytes]u8 = undefined;
    const exe_path = exe_buf[0..try exe.realPath(io, &exe_buf)];
    const installed = try Dir.path.join(arena, &.{ config_path, "extensions" });
    const bundled = try Dir.path.join(arena, &.{ exe_path, "catalog" });
    if (uri.localPath(command) != null) return inspect(arena, io, command, installed, bundled);
    for (command) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '-' and ch != '.')
        return error.InvalidExecutable;
    const name = if (std.ascii.endsWithIgnoreCase(command, ".exe")) command else try std.mem.concat(arena, u8, &.{ command, ".exe" });
    var parts = std.mem.splitScalar(u8, env.get("PATH") orelse return error.FileNotFound, ';');
    while (parts.next()) |part| {
        const dir = std.mem.trim(u8, part, " \t\"");
        if (uri.localPath(dir) == null) continue;
        const path = try Dir.path.join(arena, &.{ dir, name });
        return inspect(arena, io, path, installed, bundled) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => continue,
            else => return err,
        };
    }
    return error.FileNotFound;
}

fn inspect(arena: Allocator, io: Io, path: []const u8, installed: []const u8, bundled: []const u8) !Candidate {
    if (!std.ascii.endsWithIgnoreCase(path, ".exe")) return error.InvalidExecutable;
    const file = try openPinned(arena, path);
    defer file.close(io);
    if ((try file.stat(io)).kind != .file) return error.InvalidExecutable;
    var storage: [Dir.max_path_bytes]u8 = undefined;
    const canonical = storage[0..try file.realPath(io, &storage)];
    if (uri.localPath(canonical) == null or uri.within(installed, canonical) or
        uri.within(bundled, canonical)) return error.InvalidExecutable;
    return .{ .path = try arena.dupe(u8, canonical), .sha256 = try fingerprint(io, file) };
}

/// Denies write/delete sharing until the caller has created the child process.
pub fn verified(gpa: Allocator, io: Io, path: []const u8, expected: Digest) !Io.File {
    const file = try openPinned(gpa, path);
    errdefer file.close(io);
    if ((try file.stat(io)).kind != .file) return error.InvalidExecutable;
    var storage: [Dir.max_path_bytes]u8 = undefined;
    const actual = storage[0..try file.realPath(io, &storage)];
    const digest = try fingerprint(io, file);
    if (!std.mem.eql(u8, path, actual) or !std.mem.eql(u8, &expected, &digest))
        return error.ExecutableChanged;
    return file;
}

fn openPinned(gpa: Allocator, path: []const u8) !Io.File {
    const wide = try std.unicode.wtf8ToWtf16LeAllocZ(gpa, path);
    defer gpa.free(wide);
    const generic_read = 0x80000000;
    const share_read = 1;
    const open_existing = 3;
    const no_follow = 0x00200000;
    const handle = CreateFileW(wide, generic_read, share_read, null, open_existing, no_follow, null);
    if (handle == w.INVALID_HANDLE_VALUE) return switch (w.GetLastError()) {
        .FILE_NOT_FOUND, .PATH_NOT_FOUND => error.FileNotFound,
        else => error.InvalidExecutable,
    };
    return .{ .handle = handle, .flags = .{ .nonblocking = false } };
}

extern "kernel32" fn CreateFileW(
    w.LPCWSTR,
    u32,
    u32,
    ?*const w.SECURITY_ATTRIBUTES,
    u32,
    u32,
    ?w.HANDLE,
) callconv(.winapi) w.HANDLE;

/// Hashes at most 256 MiB from offset zero, regardless of earlier reads.
pub fn fingerprint(io: Io, file: Io.File) !Digest {
    var hasher = Sha256.init(.{});
    var buffer: [32 * 1024]u8 = undefined;
    const limit = 256 * 1024 * 1024;
    var offset: u64 = 0;
    while (true) {
        const count = try file.readPositional(io, &.{&buffer}, offset);
        if (count == 0) break;
        if (count > limit - offset) return error.InvalidExecutable;
        offset += count;
        hasher.update(buffer[0..count]);
    }
    return hasher.finalResult();
}

/// Inherit only variables required for a local toolchain, not application secrets.
pub fn environment(gpa: Allocator, parent: *const Map) Allocator.Error!Map {
    var child = Map.init(gpa);
    errdefer child.deinit();
    for ([_][]const u8{ "PATH", "SystemRoot", "WINDIR", "TEMP", "TMP", "USERPROFILE", "LOCALAPPDATA" }) |key| {
        if (parent.get(key)) |value| try child.put(key, value);
    }
    return child;
}

test "attach executable fingerprint starts at zero after reading its header" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const contents = "executable header followed by the image";
    try tmp.dir.writeFile(t.io, .{ .sub_path = "image.exe", .data = contents });
    const file = try tmp.dir.openFile(t.io, "image.exe", .{});
    defer file.close(t.io);
    var header: [6]u8 = undefined;
    try t.expectEqual(header.len, try file.readPositionalAll(t.io, &header, 0));
    var expected: Digest = undefined;
    Sha256.hash(contents, &expected, .{});
    try t.expectEqual(expected, try fingerprint(t.io, file));
}
