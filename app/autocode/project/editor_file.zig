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
        for ([_][]const u8{ ".git", ".zig-cache", "zig-out", "node_modules", trash_name }) |ignored|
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
    if (!validRelative(path)) return error.InvalidPath;
    const root_dir = try projectDir(io, root, null);
    defer root_dir.close(io);
    return openPath(io, root_dir, parentPath(path));
}

fn projectDir(io: Io, root: []const u8, expected: ?File.INode) !Dir {
    if (!validRoot(root)) return error.InvalidPath;
    const anchor = rootAnchor(root).?;
    var dir = try openDir(io, .cwd(), root[0..anchor]);
    errdefer dir.close(io);
    var roots = std.mem.tokenizeAny(u8, root[anchor..], root_separators);
    while (roots.next()) |part| {
        const next = try openDir(io, dir, part);
        dir.close(io);
        dir = next;
    }
    if (expected) |inode| if ((try dir.stat(io)).inode != inode) return error.Conflict;
    return dir;
}

fn parentPath(path: []const u8) []const u8 {
    return if (std.mem.lastIndexOfScalar(u8, path, '/')) |i| path[0..i] else "";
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

pub const trash_name = ".zigui-trash";
pub const TreeKind = enum { file, directory };
pub const TreeOperation = enum { create, move, copy, trash, inspect };

pub fn validTreeName(name: []const u8) bool {
    return component(name) and validRelative(name);
}

pub fn applyTree(allocator: Allocator, io: Io, root: []const u8, inode: File.INode, operation: TreeOperation, kind: TreeKind, source: []const u8, destination: []const u8, policy: anytype) !void {
    if (operation != .create and (!validRelative(source) or !policy.permits(source))) return error.RestrictedPath;
    if (operation == .create or operation == .move or operation == .copy) {
        if (!validRelative(destination) or !policy.permits(destination)) return error.RestrictedPath;
    }
    const root_dir = try projectDir(io, root, inode);
    defer root_dir.close(io);
    if (operation == .create or operation == .move or operation == .copy) {
        const dest = try openPath(io, root_dir, parentPath(destination));
        defer dest.close(io);
        if (operation == .create) return dest.createDir(io, basename(destination), .default_dir);
        if (dest.statFile(io, basename(destination), .{ .follow_symlinks = false })) |_| return error.PathAlreadyExists else |err| {
            if (err != error.FileNotFound) return err;
        }
        const src = try openPath(io, root_dir, parentPath(source));
        defer src.close(io);
        if (operation == .move) {
            try walkTree(allocator, io, src, source, kind, destination, null, policy);
            return src.renamePreserve(basename(source), dest, basename(destination), io);
        }
        if (kind == .file) {
            var budget: u64 = tree_copy_limit;
            return copyRegular(io, src, basename(source), dest, basename(destination), &budget);
        }
        try walkTree(allocator, io, src, source, kind, destination, null, policy);
        // Publish a complete directory or nothing. A failed copy leaves only its
        // isolated staging folder in recoverable trash, never a partial destination.
        const trash = try openTrash(io, root_dir);
        defer trash.close(io);
        const slot = try newTrashSlot(io, trash);
        const staging = try openDir(io, trash, &slot);
        defer staging.close(io);
        try walkTree(allocator, io, src, source, kind, destination, staging, policy);
        try staging.renamePreserve(basename(destination), dest, basename(destination), io);
        trash.deleteDir(io, &slot) catch {};
        return;
    }
    const src = try openPath(io, root_dir, parentPath(source));
    defer src.close(io);
    try walkTree(allocator, io, src, source, kind, "", null, policy);
    if (operation == .inspect) return;
    const trash = try openTrash(io, root_dir);
    defer trash.close(io);
    const slot = try newTrashSlot(io, trash);
    errdefer trash.deleteDir(io, &slot) catch {};
    const folder = try openDir(io, trash, &slot);
    defer folder.close(io);
    try src.renamePreserve(basename(source), folder, basename(source), io);
}

fn openPath(io: Io, root: Dir, relative: []const u8) !Dir {
    var dir = try openDir(io, root, ".");
    errdefer dir.close(io);
    if (relative.len == 0) return dir;
    var parts = std.mem.splitScalar(u8, relative, '/');
    while (parts.next()) |part| {
        const next = try openDir(io, dir, part);
        dir.close(io);
        dir = next;
    }
    return dir;
}

fn openTrash(io: Io, root: Dir) !Dir {
    root.createDir(io, trash_name, .default_dir) catch |err| if (err != error.PathAlreadyExists) return err;
    return openDir(io, root, trash_name);
}

fn newTrashSlot(io: Io, trash: Dir) ![32]u8 {
    var random: u128 = undefined;
    io.random(std.mem.asBytes(&random));
    const name = std.fmt.hex(random);
    try trash.createDir(io, &name, .default_dir);
    return name;
}

const tree_copy_limit = 64 * 1024 * 1024;

/// Copies a regular local file by value. Neither source links nor destination replacement is allowed.
pub fn importFile(io: Io, root: []const u8, inode: File.INode, source: []const u8, destination: []const u8, budget: *u64) !void {
    if (!validRelative(destination) or !Dir.path.isAbsolute(source)) return error.InvalidPath;
    if (builtin.os.tag == .windows and Dir.path.getWin32PathType(u8, source) != .drive_absolute) return error.InvalidPath;
    const name = Dir.path.basename(source);
    if (!validTreeName(name)) return error.InvalidPath;
    const source_parent = try projectDir(io, Dir.path.dirname(source) orelse return error.InvalidPath, null);
    defer source_parent.close(io);
    const target = try projectDir(io, root, inode);
    defer target.close(io);
    const dest = try openPath(io, target, parentPath(destination));
    defer dest.close(io);
    try copyRegular(io, source_parent, name, dest, basename(destination), budget);
}

fn copyRegular(io: Io, src: Dir, name: []const u8, dest: Dir, new_name: []const u8, budget: *u64) !void {
    const input = try openRegular(src, io, name, .read_only);
    defer input.close(io);
    const before = try input.stat(io);
    if (before.nlink != 1) return error.RestrictedPath;
    if (before.size > budget.*) return error.TooLarge;
    var temp = try dest.createFileAtomic(io, new_name, .{ .permissions = before.permissions });
    defer temp.deinit(io);
    var buf: [32 * 1024]u8 = undefined;
    var offset: u64 = 0;
    while (offset < before.size) {
        const chunk = buf[0..@min(buf.len, before.size - offset)];
        if (try input.readPositionalAll(io, chunk, offset) != chunk.len) return error.Conflict;
        try temp.file.writeStreamingAll(io, chunk);
        offset += chunk.len;
    }
    const after = try input.stat(io);
    if (before.size != after.size or !std.meta.eql(before.mtime, after.mtime) or
        !std.meta.eql(before.ctime, after.ctime)) return error.Conflict;
    try temp.file.sync(io);
    try temp.link(io);
    budget.* -= before.size;
}

fn walkTree(allocator: Allocator, io: Io, source_parent: Dir, source: []const u8, kind: TreeKind, destination: []const u8, staging: ?Dir, policy: anytype) !void {
    var entries: usize = 4096;
    var budget: u64 = tree_copy_limit;
    try walkBranch(allocator, io, source_parent, source, kind, destination, staging, policy, &entries, &budget);
}

fn walkBranch(allocator: Allocator, io: Io, parent: Dir, source: []const u8, kind: TreeKind, destination: []const u8, staging: ?Dir, policy: anytype, entries: *usize, budget: *u64) !void {
    if (entries.* == 0) return error.TooLarge;
    entries.* -= 1;
    if (!validRelative(source) or !policy.permits(source) or
        (destination.len != 0 and (!validRelative(destination) or !policy.permits(destination)))) return error.RestrictedPath;
    const name = basename(source);
    const info = try parent.statFile(io, name, .{ .follow_symlinks = false });
    if (kind == .file) {
        if (info.kind != .file or info.nlink != 1) return error.RestrictedPath;
        if (staging) |dir| try copyRegular(io, parent, name, dir, basename(destination), budget);
        return;
    }
    if (info.kind != .directory) return error.RestrictedPath;
    const dir = try parent.openDir(io, name, .{ .follow_symlinks = false, .iterate = true });
    defer dir.close(io);
    if ((try dir.stat(io)).kind != .directory) return error.RestrictedPath;
    const staged: ?Dir = if (staging) |base| blk: {
        try base.createDir(io, basename(destination), .default_dir);
        break :blk try openDir(io, base, basename(destination));
    } else null;
    defer if (staged) |sub| sub.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |child| {
        const src = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ source, child.name });
        defer allocator.free(src);
        const dst = if (destination.len == 0) "" else try std.fmt.allocPrint(allocator, "{s}/{s}", .{ destination, child.name });
        defer if (destination.len != 0) allocator.free(dst);
        if (!validRelative(src) or !policy.permits(src)) return error.RestrictedPath;
        const child_kind = switch (child.kind) {
            .unknown => switch ((try dir.statFile(io, child.name, .{ .follow_symlinks = false })).kind) {
                .directory => TreeKind.directory,
                .file => TreeKind.file,
                else => return error.RestrictedPath,
            },
            .directory => TreeKind.directory,
            .file => TreeKind.file,
            else => return error.RestrictedPath,
        };
        try walkBranch(allocator, io, dir, src, child_kind, dst, staged, policy, entries, budget);
    }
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
    try tmp.dir.writeFile(io, .{ .sub_path = "edit.txt", .data = "external" });
    try t.expectError(error.Conflict, save(gpa, io, root, "edit.txt", original.version.hash, null, "draft"));
    const written = try save(gpa, io, root, "edit.txt", digest("external"), null, "\xef\xbb\xbfnew\r\n");
    const saved = try read(gpa, io, root, "edit.txt");
    defer gpa.free(saved.bytes);
    try t.expectEqualStrings("\xef\xbb\xbfnew\r\n", saved.bytes);
    try t.expectEqualDeep(saved.version, written);
}

test "[integration] save refuses a linked file and a linked parent directory" {
    const t = std.testing;
    const policy = @import("test_policy");
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var storage: [Dir.max_path_bytes]u8 = undefined;
    const root = storage[0..try tmp.dir.realPath(t.io, &storage)];
    try tmp.dir.writeFile(t.io, .{ .sub_path = "edit.txt", .data = "old" });
    try policy.link("editor save", tmp.dir, "edit.txt", "linked.txt", .file);
    try t.expectError(error.NotRegularFile, save(
        t.allocator,
        t.io,
        root,
        "linked.txt",
        digest("old"),
        null,
        "draft",
    ));
    try tmp.dir.createDirPath(t.io, "real");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "real/inside.txt", .data = "before" });
    try policy.link("editor save", tmp.dir, "real", "linked-dir", .directory);
    const result = save(
        t.allocator,
        t.io,
        root,
        "linked-dir/inside.txt",
        digest("before"),
        null,
        "after",
    );
    if (result) |_| return error.FollowedDirectorySymlink else |err| switch (err) {
        error.NotDirectory, error.NotDir, error.SymLinkLoop => {},
        else => return err,
    }
}

test "project tree operations never overwrite and trash entire safe folders" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const io = t.io;
    const allocator = t.allocator;
    var storage: [Dir.max_path_bytes]u8 = undefined;
    const root = storage[0..try tmp.dir.realPath(io, &storage)];
    const inode = (try tmp.dir.stat(io)).inode;
    const policy = struct {
        pub fn permits(_: @This(), path: []const u8) bool {
            return !std.mem.endsWith(u8, path, "secret.txt");
        }
    }{};
    try applyTree(allocator, io, root, inode, .create, .directory, "", "parent", policy);
    try tmp.dir.writeFile(io, .{ .sub_path = "parent/file.bin", .data = "\x00\xff" });
    try tmp.dir.writeFile(io, .{ .sub_path = "parent/secret.txt", .data = "private" });
    try t.expectError(error.RestrictedPath, applyTree(allocator, io, root, inode, .copy, .directory, "parent", "copy", policy));
    try t.expectError(error.RestrictedPath, applyTree(allocator, io, root, inode, .trash, .directory, "parent", "", policy));
    try t.expectError(error.Conflict, applyTree(allocator, io, root, inode ^ 1, .move, .directory, "parent", "changed", policy));
    try tmp.dir.deleteFile(io, "parent/secret.txt");
    try applyTree(allocator, io, root, inode, .copy, .directory, "parent", "copy", policy);
    try t.expectError(error.PathAlreadyExists, applyTree(allocator, io, root, inode, .move, .directory, "parent", "copy", policy));
    try applyTree(allocator, io, root, inode, .move, .file, "copy/file.bin", "copy/renamed.bin", policy);
    try applyTree(allocator, io, root, inode, .trash, .directory, "copy", "", policy);
    try t.expectError(error.FileNotFound, tmp.dir.statFile(io, "copy", .{}));
    const trash = try tmp.dir.openDir(io, trash_name, .{ .iterate = true });
    defer trash.close(io);
    var iter = trash.iterate();
    const item = (try iter.next(io)) orelse return error.MissingTrashEntry;
    const slot = try trash.openDir(io, item.name, .{});
    defer slot.close(io);
    const payload = try slot.openFile(io, "copy/renamed.bin", .{});
    defer payload.close(io);
    var bytes: [2]u8 = undefined;
    try t.expectEqual(@as(usize, 2), try payload.readPositionalAll(io, &bytes, 0));
    try t.expectEqualStrings("\x00\xff", &bytes);
    const source = try Dir.path.join(allocator, &.{ root, "parent", "file.bin" });
    defer allocator.free(source);
    if (builtin.os.tag != .windows or Dir.path.getWin32PathType(u8, source) == .drive_absolute) {
        var budget: u64 = 2;
        try importFile(io, root, inode, source, "imported.bin", &budget);
        try t.expectEqual(@as(u64, 0), budget);
        budget = 2;
        try t.expectError(error.PathAlreadyExists, importFile(io, root, inode, source, "imported.bin", &budget));
        const imported = try tmp.dir.openFile(io, "imported.bin", .{});
        defer imported.close(io);
        var raw_import: [2]u8 = undefined;
        try t.expectEqual(@as(usize, 2), try imported.readPositionalAll(io, &raw_import, 0));
        try t.expectEqualStrings("\x00\xff", &raw_import);
    }
}
