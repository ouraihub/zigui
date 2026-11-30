//! Writes existing regular workspace files only. Parent directories are opened
//! one component at a time so a symlink or junction cannot redirect a save.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Dir = Io.Dir;
const File = Io.File;
const Allocator = std.mem.Allocator;
const Sha = std.crypto.hash.sha2.Sha256;

pub const max_bytes = 256 * 1024;
pub const Digest = [Sha.digest_length]u8;

pub fn digest(bytes: []const u8) Digest {
    var hash: Digest = undefined;
    Sha.hash(bytes, &hash, .{});
    return hash;
}

pub const Version = struct {
    hash: Digest,
    inode: File.INode,
    modified: Io.Timestamp,
    changed: Io.Timestamp,
    permissions: File.Permissions,

    fn from(bytes: []const u8, info: File.Stat) Version {
        return .{ .hash = digest(bytes), .inode = info.inode, .modified = info.mtime, .changed = info.ctime, .permissions = info.permissions };
    }
};

pub const Snapshot = struct { bytes: []u8, version: Version };

fn component(name: []const u8) bool {
    if (name.len == 0 or name.len > 1020 or !std.unicode.utf8ValidateSlice(name) or
        std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..") or
        std.mem.indexOfAny(u8, name, "/\\:<>\"|?*") != null or name[name.len - 1] == '.' or name[name.len - 1] == ' ')
        return false;
    for (name) |ch| if (ch < 32) return false;
    const base = std.mem.trimEnd(u8, name[0 .. std.mem.indexOfScalar(u8, name, '.') orelse name.len], " ");
    for ([_][]const u8{ "CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$" }) |device|
        if (std.ascii.eqlIgnoreCase(base, device)) return false;
    if (base.len > 3 and (std.ascii.eqlIgnoreCase(base[0..3], "COM") or std.ascii.eqlIgnoreCase(base[0..3], "LPT"))) {
        const number = base[3..];
        if ((number.len == 1 and std.ascii.isDigit(number[0])) or
            std.mem.eql(u8, number, "¹") or std.mem.eql(u8, number, "²") or std.mem.eql(u8, number, "³")) return false;
    }
    return true;
}

pub fn validRelative(path: []const u8) bool {
    if (path.len == 0 or path.len > 4096) return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    var depth: usize = 0;
    while (parts.next()) |part| {
        depth += 1;
        if (depth > 256 or !component(part)) return false;
        for ([_][]const u8{ ".git", ".zig-cache", "zig-out", "node_modules" }) |ignored|
            if (std.ascii.eqlIgnoreCase(part, ignored)) return false;
    }
    return true;
}

fn rootAnchor(path: []const u8) ?usize {
    if (path.len == 0 or path.len > 4096 or !std.unicode.utf8ValidateSlice(path)) return null;
    if (builtin.os.tag != .windows) return if (path[0] == '/') 1 else null;
    return switch (Dir.path.getWin32PathType(u8, path)) {
        .drive_absolute => if (std.ascii.isAlphabetic(path[0])) 3 else null,
        .unc_absolute => blk: {
            var parts = std.mem.tokenizeAny(u8, path[2..], "/\\");
            if (!component(parts.next() orelse break :blk null)) break :blk null;
            const share = parts.next() orelse break :blk null;
            if (!component(share)) break :blk null;
            break :blk @intFromPtr(share.ptr) - @intFromPtr(path.ptr) + share.len;
        },
        else => null,
    };
}

const root_separators = if (builtin.os.tag == .windows) "/\\" else "/";

pub fn validRoot(path: []const u8) bool {
    const anchor = rootAnchor(path) orelse return false;
    var parts = std.mem.tokenizeAny(u8, path[anchor..], root_separators);
    while (parts.next()) |part| if (!component(part)) return false;
    return true;
}

fn openDir(io: Io, parent: Dir, name: []const u8) !Dir {
    const dir = try parent.openDir(io, name, .{ .follow_symlinks = false });
    errdefer dir.close(io);
    if ((try dir.stat(io)).kind != .directory) return error.NotDirectory;
    return dir;
}

fn parentDir(io: Io, root: []const u8, path: []const u8) !Dir {
    if (!validRoot(root) or !validRelative(path)) return error.InvalidPath;
    const anchor = rootAnchor(root).?;
    var dir = try openDir(io, .cwd(), root[0..anchor]);
    errdefer dir.close(io);
    var roots = std.mem.tokenizeAny(u8, root[anchor..], root_separators);
    while (roots.next()) |part| {
        const next = try openDir(io, dir, part);
        dir.close(io);
        dir = next;
    }
    if (std.mem.lastIndexOfScalar(u8, path, '/')) |end| {
        var parts = std.mem.splitScalar(u8, path[0..end], '/');
        while (parts.next()) |part| {
            const next = try openDir(io, dir, part);
            dir.close(io);
            dir = next;
        }
    }
    return dir;
}

fn basename(path: []const u8) []const u8 {
    return if (std.mem.lastIndexOfScalar(u8, path, '/')) |i| path[i + 1 ..] else path;
}

fn openRegular(dir: Dir, io: Io, name: []const u8, mode: Dir.OpenFileOptions.Mode) !File {
    if ((try dir.statFile(io, name, .{ .follow_symlinks = false })).kind != .file) return error.NotRegularFile;
    const file = try dir.openFile(io, name, .{ .mode = mode, .allow_directory = false, .follow_symlinks = false });
    errdefer file.close(io);
    if ((try file.stat(io)).kind != .file) return error.NotRegularFile;
    return file;
}

fn readFile(gpa: Allocator, io: Io, file: File) !Snapshot {
    const before = try file.stat(io);
    if (before.size > max_bytes) return error.TooLarge;
    const bytes = try gpa.alloc(u8, @intCast(before.size));
    errdefer gpa.free(bytes);
    const count = try file.readPositionalAll(io, bytes, 0);
    const after = try file.stat(io);
    if (count != bytes.len or before.size != after.size or !std.meta.eql(before.mtime, after.mtime) or
        !std.meta.eql(before.ctime, after.ctime)) return error.Conflict;
    if (!validText(bytes)) return error.InvalidUtf8;
    return .{ .bytes = bytes, .version = .from(bytes, after) };
}

pub fn validText(bytes: []const u8) bool {
    return bytes.len <= max_bytes and std.mem.indexOfScalar(u8, bytes, 0) == null and std.unicode.utf8ValidateSlice(bytes);
}

pub fn read(gpa: Allocator, io: Io, root: []const u8, path: []const u8) !Snapshot {
    const parent = try parentDir(io, root, path);
    defer parent.close(io);
    const file = try openRegular(parent, io, basename(path), .read_only);
    defer file.close(io);
    return readFile(gpa, io, file);
}

/// Sync and atomically replace the pathname, not the referent of a link.
/// A portable rename has no compare-and-swap operation: verify again after
/// staging, immediately before rename. Uncooperative writers can still race
/// that final syscall; even then a raced-in symlink's referent is never written.
pub fn save(gpa: Allocator, io: Io, root: []const u8, path: []const u8, expected: Digest, identity: ?Version, bytes: []const u8) !Version {
    if (!validText(bytes)) return error.InvalidUtf8;
    const name = basename(path);
    const dir = try parentDir(io, root, path);
    defer dir.close(io);
    const first = try openRegular(dir, io, name, .read_write);
    defer first.close(io);
    const baseline = try readFile(gpa, io, first);
    defer gpa.free(baseline.bytes);
    if (!std.mem.eql(u8, &baseline.version.hash, &expected) or
        (identity != null and !std.meta.eql(identity.?, baseline.version))) return error.Conflict;

    var temp = try dir.createFileAtomic(io, name, .{ .replace = true, .permissions = baseline.version.permissions });
    defer temp.deinit(io);
    try temp.file.writeStreamingAll(io, bytes);
    if (builtin.os.tag != .windows) try temp.file.setPermissions(io, baseline.version.permissions);
    try temp.file.sync(io);
    // The temporary write handle does not necessarily grant FILE_READ_ATTRIBUTES.
    const staged = try dir.statFile(io, &std.fmt.hex(temp.file_basename_hex), .{ .follow_symlinks = false });

    const current_dir = try parentDir(io, root, path);
    defer current_dir.close(io);
    if ((try current_dir.stat(io)).inode != (try dir.stat(io)).inode) return error.Conflict;
    const current = try openRegular(current_dir, io, name, .read_only);
    defer current.close(io);
    const checked = try readFile(gpa, io, current);
    defer gpa.free(checked.bytes);
    if (!std.meta.eql(baseline.version, checked.version)) return error.Conflict;
    try temp.replace(io);
    const installed = dir.statFile(io, name, .{ .follow_symlinks = false }) catch staged;
    // Windows can finalize the write timestamp when the temporary handle closes.
    // Only accept metadata from the file installed by this rename.
    return .from(bytes, if (installed.kind == .file and installed.inode == staged.inode and
        installed.size == staged.size) installed else staged);
}

/// Creates a new workspace file; never replaces an existing path or follows a link.
pub fn saveCopy(io: Io, root: []const u8, path: []const u8, bytes: []const u8) !void {
    if (!validText(bytes)) return error.InvalidUtf8;
    const dir = try parentDir(io, root, path);
    defer dir.close(io);
    var temp = try dir.createFileAtomic(io, basename(path), .{});
    defer temp.deinit(io);
    try temp.file.writeStreamingAll(io, bytes);
    try temp.file.sync(io);
    const current = try parentDir(io, root, path);
    defer current.close(io);
    if ((try current.stat(io)).inode != (try dir.stat(io)).inode) return error.Conflict;
    try temp.link(io);
}

test "save refuses stale bytes and only replaces validated regular workspace files" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const io = t.io;
    const gpa = t.allocator;
    try tmp.dir.writeFile(io, .{ .sub_path = "edit.txt", .data = "old" });
    var storage: [Dir.max_path_bytes]u8 = undefined;
    const root = storage[0..try tmp.dir.realPath(io, &storage)];
    const original = try read(gpa, io, root, "edit.txt");
    defer gpa.free(original.bytes);
    try t.expectError(error.InvalidPath, save(gpa, io, root, "../edit.txt", original.version.hash, null, "draft"));
    try t.expect(!validRelative("sub/CON.txt"));
    try t.expect(!validRelative("file.txt:stream"));
    if (tmp.dir.symLink(io, "edit.txt", "linked.txt", .{})) |_| {
        try t.expectError(error.NotRegularFile, save(gpa, io, root, "linked.txt", original.version.hash, null, "draft"));
    } else |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => if (builtin.os.tag != .windows) return err,
        else => return err,
    }
    try tmp.dir.createDirPath(io, "real");
    try tmp.dir.writeFile(io, .{ .sub_path = "real/inside.txt", .data = "before" });
    if (tmp.dir.symLink(io, "real", "linked-dir", .{ .is_directory = true })) |_| {
        if (save(gpa, io, root, "linked-dir/inside.txt", digest("before"), null, "after")) |_| {
            return error.FollowedDirectorySymlink;
        } else |err| switch (err) {
            error.NotDirectory, error.NotDir, error.SymLinkLoop => {},
            else => return err,
        }
    } else |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => if (builtin.os.tag != .windows) return err,
        else => return err,
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "edit.txt", .data = "external" });
    try t.expectError(error.Conflict, save(gpa, io, root, "edit.txt", original.version.hash, null, "draft"));
    const written = try save(gpa, io, root, "edit.txt", digest("external"), null, "\xef\xbb\xbfnew\r\n");
    const saved = try read(gpa, io, root, "edit.txt");
    defer gpa.free(saved.bytes);
    try t.expectEqualStrings("\xef\xbb\xbfnew\r\n", saved.bytes);
    try t.expectEqualDeep(saved.version, written);
}
