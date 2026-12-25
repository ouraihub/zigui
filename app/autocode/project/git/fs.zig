//! Handle-relative filesystem operations for explicit local Git writes.
const std = @import("std");
const builtin = @import("builtin");
const git = @import("repository.zig");
const editor = @import("../editor_file.zig");
const privacy = @import("../privacy.zig");
const Io = std.Io;
const Dir = Io.Dir;
const File = Io.File;
const Allocator = std.mem.Allocator;

pub const Directory = @import("../links.zig").Directory;

pub fn openRoot(io: Io, path: []const u8, inode: File.INode) !Directory {
    if (!editor.validRoot(path)) return error.InvalidRoot;
    // No UNC/device paths. Each component must be opened without following a link.
    const anchor = if (builtin.os.tag == .windows) blk: {
        if (Dir.path.getWin32PathType(u8, path) != .drive_absolute) return error.Unsupported;
        break :blk 3;
    } else 1;
    const separators = if (builtin.os.tag == .windows) "/\\" else "/";
    var root = Directory.open(io, .cwd(), path[0..anchor], false) catch return error.WorkspaceChanged;
    errdefer root.dir.close(io);
    var parts = std.mem.tokenizeAny(u8, path[anchor..], separators);
    while (parts.next()) |part| {
        const next = Directory.open(io, root.dir, part, false) catch return error.WorkspaceChanged;
        root.dir.close(io);
        root = next;
    }
    if (root.inode != inode) return error.WorkspaceChanged;
    return root;
}

pub fn info(io: Io, dir: Dir, name: []const u8) !?File.Stat {
    return dir.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => null,
        else => err,
    };
}

pub fn requireAbsent(io: Io, dir: Dir, names: []const []const u8) !void {
    for (names) |name| if (try info(io, dir, name) != null) return error.Unsupported;
}

pub fn requireDir(io: Io, dir: Dir, name: []const u8, iterate: bool) !Directory {
    return Directory.open(io, dir, name, iterate) catch |err| switch (err) {
        error.NotDir, error.SymLinkLoop, error.FileNotFound => error.Unsupported,
        else => err,
    };
}

pub fn checkDir(io: Io, dir: Dir, name: []const u8, inode: File.INode) !void {
    const stat = try info(io, dir, name) orelse return error.WorkspaceChanged;
    if (stat.kind != .directory or stat.inode != inode) return error.WorkspaceChanged;
}

pub fn requireEmpty(io: Io, dir: Dir, name: []const u8) !void {
    if (try info(io, dir, name) == null) return;
    const sub = (try requireDir(io, dir, name, true)).dir;
    defer sub.close(io);
    var iter = sub.iterate();
    if (try iter.next(io) != null) return error.Unsupported;
}

pub fn validPath(path: []const u8) bool {
    if (!editor.validRelative(path)) return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (std.ascii.eqlIgnoreCase(part, "git~1")) return false;
        if (builtin.os.tag == .windows) {
            // Short names and OS-specific case aliases must not bypass the path policy.
            if (std.mem.indexOfScalar(u8, part, '~') != null) return false;
            for ([_][]const u8{ ".git", ".zig-cache", ".zigui-trash", "zig-out", "node_modules" }) |reserved| {
                if (std.os.windows.eqlIgnoreCaseWtf8(part, reserved)) return false;
            }
        }
    }
    return true;
}

pub fn checkPrivate(patterns: []const []const u8, path: []const u8) !void {
    if (!validPath(path)) return error.PrivatePath;
    var end = path.len;
    while (true) {
        if (privacy.private(patterns, path[0..end])) return error.PrivatePath;
        end = std.mem.lastIndexOfScalar(u8, path[0..end], '/') orelse return;
    }
}

pub fn validBranch(branch: []const u8) bool {
    if (branch.len == 0 or branch.len > 238 or !editor.validRelative(branch) or
        std.ascii.eqlIgnoreCase(branch, "HEAD") or std.mem.eql(u8, branch, "@") or branch[0] == '-' or
        std.mem.indexOf(u8, branch, "..") != null or std.mem.indexOf(u8, branch, "@{") != null)
        return false;
    var parts = std.mem.splitScalar(u8, branch, '/');
    while (parts.next()) |part| {
        if (part[0] == '.' or std.ascii.endsWithIgnoreCase(part, ".lock")) return false;
        for (part) |ch| if (ch <= ' ' or ch == 0x7f or std.mem.indexOfScalar(u8, "~^[", ch) != null) return false;
    }
    return true;
}

const WorkPath = struct { dir: Dir, name: []const u8 };
pub const WorkFile = struct { bytes: []const u8, mode: u32, stat: File.Stat };

/// Only an absent component proves a deletion; never traverse nested repositories.
fn workPath(io: Io, root: Dir, path: []const u8) !?WorkPath {
    var current = root;
    var retained = false;
    defer if (!retained and current.handle != root.handle) current.close(io);
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |name| {
        if (current.handle != root.handle) try requireAbsent(io, current, &.{".git"});
        if (parts.peek() != null) {
            const before = try info(io, current, name) orelse return null;
            if (before.kind != .directory) return error.UnsafePath;
            const next = try requireDir(io, current, name, false);
            if (current.handle != root.handle) current.close(io);
            current = next.dir;
            if (next.inode != before.inode) return error.WorkspaceChanged;
            continue;
        }
        retained = true;
        return .{ .dir = current, .name = name };
    }
    unreachable;
}

pub fn workFile(a: Allocator, io: Io, root: Dir, path: []const u8) !?WorkFile {
    const target = try workPath(io, root, path) orelse return null;
    defer if (target.dir.handle != root.handle) target.dir.close(io);
    return readWorkFile(a, io, target);
}

fn readWorkFile(a: Allocator, io: Io, target: WorkPath) !?WorkFile {
    const before = try info(io, target.dir, target.name) orelse return null;
    if (before.kind != .file or before.nlink != 1) return error.UnsafePath;
    const file = try target.dir.openFile(io, target.name, .{ .allow_directory = false, .follow_symlinks = false });
    defer file.close(io);
    if (!sameFile(before, try file.stat(io))) return error.WorkspaceChanged;
    if (before.size > git.max_file_bytes - 64) return error.TooLarge;
    const bytes = try a.alloc(u8, @intCast(before.size));
    errdefer a.free(bytes);
    const n = try file.readPositionalAll(io, bytes, 0);
    if (n != bytes.len or !sameFile(before, try file.stat(io)) or
        !sameFile(before, try info(io, target.dir, target.name) orelse return error.WorkspaceChanged)) return error.WorkspaceChanged;
    const executable = builtin.os.tag != .windows and @backingInt(before.permissions) & 0o100 != 0;
    return .{ .bytes = bytes, .mode = if (executable) 0o100755 else 0o100644, .stat = before };
}

pub fn checkWorkFile(expected: ?WorkFile, current: ?WorkFile) !void {
    if ((expected == null) != (current == null)) return error.WorkspaceChanged;
    if (expected) |old| {
        const fresh = current.?;
        if (!sameFile(old.stat, fresh.stat) or !std.mem.eql(u8, old.bytes, fresh.bytes)) return error.WorkspaceChanged;
    }
}

pub fn replaceWorkFile(a: Allocator, io: Io, root: Dir, path: []const u8, expected: WorkFile, bytes: []const u8) !void {
    const target = try workPath(io, root, path) orelse return error.WorkspaceChanged;
    defer if (target.dir.handle != root.handle) target.dir.close(io);
    const before = try info(io, target.dir, target.name) orelse return error.WorkspaceChanged;
    if (!sameFile(expected.stat, before)) return error.WorkspaceChanged;
    var temp = try target.dir.createFileAtomic(io, target.name, .{ .replace = true, .permissions = before.permissions });
    defer temp.deinit(io);
    try temp.file.writeStreamingAll(io, bytes);
    if (builtin.os.tag != .windows) try temp.file.setPermissions(io, before.permissions);
    try temp.file.sync(io);

    const current = try workPath(io, root, path) orelse return error.WorkspaceChanged;
    defer if (current.dir.handle != root.handle) current.dir.close(io);
    if ((try current.dir.stat(io)).inode != (try target.dir.stat(io)).inode) return error.WorkspaceChanged;
    const actual = try readWorkFile(a, io, current);
    defer if (actual) |file| a.free(file.bytes);
    try checkWorkFile(expected, actual);
    // As with editor saves, portable rename has no compare-and-swap operation.
    try temp.replace(io);
}

fn sameFile(a: File.Stat, b: File.Stat) bool {
    return a.kind == b.kind and a.inode == b.inode and a.nlink == b.nlink and a.size == b.size and
        a.permissions == b.permissions and std.meta.eql(a.mtime, b.mtime) and std.meta.eql(a.ctime, b.ctime);
}

pub const Lock = struct {
    dir: Dir,
    name: []const u8,
    file: ?File,
    inode: File.INode,
    published: bool = false,

    pub fn acquire(io: Io, dir: Dir, name: []const u8) !Lock {
        const file = dir.createFile(io, name, .{ .exclusive = true, .read = true }) catch |err| switch (err) {
            error.PathAlreadyExists => return error.Locked,
            else => {
                if (try info(io, dir, name) != null) return error.Locked;
                return err;
            },
        };
        errdefer file.close(io);
        const stat = try file.stat(io);
        if (stat.kind != .file or stat.nlink != 1) return error.WorkspaceChanged;
        errdefer if (info(io, dir, name) catch null) |current| {
            if (current.inode == stat.inode and current.kind == .file) dir.deleteFile(io, name) catch {};
        };
        const current = try info(io, dir, name) orelse return error.WorkspaceChanged;
        if (!sameFile(stat, current)) return error.WorkspaceChanged;
        return .{ .dir = dir, .name = name, .file = file, .inode = stat.inode };
    }

    pub fn check(self: Lock, io: Io) !void {
        const stat = try info(io, self.dir, self.name) orelse return error.WorkspaceChanged;
        if (stat.kind != .file or stat.inode != self.inode or stat.nlink != 1) return error.WorkspaceChanged;
    }

    pub fn release(self: Lock, io: Io) void {
        if (self.file) |file| file.close(io);
        if (self.published) return;
        self.check(io) catch return;
        self.dir.deleteFile(io, self.name) catch {};
    }

    pub fn prepare(self: *Lock, io: Io, bytes: []const u8) !void {
        try self.file.?.writeStreamingAll(io, bytes);
        try self.file.?.sync(io);
        self.file.?.close(io);
        self.file = null;
    }

    pub fn publish(self: *Lock, io: Io, name: []const u8, existed: bool) !void {
        try self.check(io);
        if (existed) {
            try self.dir.rename(self.name, self.dir, name, io);
            self.published = true;
        } else {
            try self.dir.renamePreserve(self.name, self.dir, name, io);
            self.published = true;
            // A link/unlink fallback can succeed but leave its source behind.
            if (info(io, self.dir, self.name) catch null) |stat| {
                if (stat.kind == .file and stat.inode == self.inode) self.dir.deleteFile(io, self.name) catch {};
            }
        }
    }
};

/// Reject alternate layouts without interpreting Git settings. In particular, don't
/// resolve includes or use paths from this file; unknown format extensions fail closed.
pub fn checkConfig(a: Allocator, io: Io, dir: Dir) !void {
    const raw = try git.readOptional(a, io, dir, "config", 256 * 1024) orelse return;
    defer a.free(raw);
    if (std.mem.indexOfScalar(u8, raw, 0) != null or std.mem.startsWith(u8, raw, "\xef\xbb\xbf")) return error.Unsupported;
    var core = false;
    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |line| {
        const text = std.mem.trim(u8, line, " \t\r");
        if (text.len == 0 or text[0] == '#' or text[0] == ';') continue;
        // Escapes stay inside one value of a non-core key, e.g. a Windows remote path.
        // Continuations and escapes in headers or core keys would need a real parser.
        if (std.mem.indexOfScalar(u8, text, '\\') != null and (text[0] == '[' or core or text[text.len - 1] == '\\')) return error.Unsupported;
        if (text[0] == '[') {
            const tail = text[1..];
            const name = tail[0 .. std.mem.indexOfAny(u8, tail, " \t.]") orelse return error.Unsupported];
            for ([_][]const u8{ "extensions", "include", "includeif" }) |section|
                if (std.ascii.eqlIgnoreCase(name, section)) return error.Unsupported;
            const end = std.mem.lastIndexOfScalar(u8, text, ']') orelse return error.Unsupported;
            const rest = std.mem.trimStart(u8, text[end + 1 ..], " \t");
            if (rest.len > 0 and rest[0] != '#' and rest[0] != ';') return error.Unsupported;
            core = std.ascii.eqlIgnoreCase(std.mem.trim(u8, text[1..end], " \t"), "core");
        } else if (core) {
            const name = text[0 .. std.mem.indexOfAny(u8, text, " \t=#;") orelse text.len];
            if (std.ascii.eqlIgnoreCase(name, "worktree")) return error.Unsupported;
            const value_text = if (std.mem.indexOfScalar(u8, text, '=')) |eq| text[eq + 1 ..] else "";
            const value = std.mem.trim(u8, value_text[0 .. std.mem.indexOfAny(u8, value_text, "#;") orelse value_text.len], " \t");
            if (std.ascii.eqlIgnoreCase(name, "repositoryformatversion") and !std.mem.eql(u8, value, "0")) return error.Unsupported;
            if (std.ascii.eqlIgnoreCase(name, "bare") and !std.ascii.eqlIgnoreCase(value, "false")) return error.Unsupported;
        }
    }
}
