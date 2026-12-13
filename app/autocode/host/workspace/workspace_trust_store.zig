//! Workspace trust record storage and identity matching.
//! User-scoped trust, independent of executable/agent consent. Approval matches only the exact canonical root.
const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;
const Inode = Io.File.INode;

const file_name = "workspace-trust.json";
const max_bytes = 1024 * 1024;
pub const Decision = enum { trusted, restricted };
pub const Record = struct { path: []const u8, inode: Inode, decision: Decision };
/// Identity and metadata used to detect a replaced or updated trust file.
pub const Revision = struct { inode: Inode, size: u64, modified: Io.Timestamp };

pub fn revision(io: Io, dir: Dir) !?Revision {
    const stat = dir.statFile(io, file_name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    if (stat.kind != .file or stat.size > max_bytes) return error.InvalidTrustFile;
    return .{ .inode = stat.inode, .size = stat.size, .modified = stat.mtime };
}

fn records(a: Allocator, io: Io, dir: Dir) ![]const Record {
    const info = dir.statFile(io, file_name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    if (info.kind != .file or info.size > max_bytes) return error.InvalidTrustFile;
    const file = try dir.openFile(io, file_name, .{ .follow_symlinks = false, .allow_directory = false });
    defer file.close(io);
    if ((try file.stat(io)).kind != .file) return error.InvalidTrustFile;
    var buffer: [4096]u8 = undefined;
    var reader = file.reader(io, &buffer);
    const bytes = try reader.interface.allocRemaining(a, .limited(max_bytes));
    const loaded = try std.json.parseFromSliceLeaky([]const Record, a, bytes, .{});
    for (loaded) |record| {
        if (!std.unicode.utf8ValidateSlice(record.path) or std.mem.indexOfScalar(u8, record.path, 0) != null or
            !Dir.path.isAbsolute(record.path) or record.path.len > Dir.max_path_bytes) return error.InvalidTrustFile;
    }
    return loaded;
}

pub fn lookup(gpa: Allocator, io: Io, dir: Dir, root: []const u8, inode: Inode) !?Decision {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var exact: ?Decision = null;
    for (try records(arena.allocator(), io, dir)) |record| {
        if (record.decision == .restricted and samePath(record.path, root)) return .restricted;
        if (record.decision == .trusted and record.inode == inode and std.mem.eql(u8, record.path, root)) exact = .trusted;
        // A revocation covers automatic blanket trust below that root, not explicit child approvals.
        if (record.decision == .restricted and restrictedAncestor(record.path, root) and exact == null) exact = .restricted;
    }
    return exact;
}

fn samePath(a: []const u8, b: []const u8) bool {
    return if (@import("builtin").os.tag == .windows) std.os.windows.eqlIgnoreCaseWtf8(a, b) else std.mem.eql(u8, a, b);
}

fn restrictedAncestor(ancestor_path: []const u8, root: []const u8) bool {
    var parent = Dir.path.dirname(root);
    while (parent) |path| : (parent = Dir.path.dirname(path)) {
        if (samePath(ancestor_path, path)) return true;
    }
    return false;
}

pub fn save(gpa: Allocator, io: Io, dir: Dir, record: Record) !void {
    const lock = try dir.createFile(io, "workspace-trust.lock", .{
        .truncate = false,
        .lock = .exclusive,
        .lock_nonblocking = true,
        .resolve_beneath = true,
    });
    defer lock.close(io);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var next: std.ArrayList(Record) = .empty;
    for (try records(a, io, dir)) |existing| {
        if (!(std.mem.eql(u8, existing.path, record.path) or
            (existing.decision == .restricted and samePath(existing.path, record.path)))) try next.append(a, existing);
    }
    try next.append(a, record);
    const bytes = try std.json.Stringify.valueAlloc(a, next.items, .{});
    if (bytes.len >= max_bytes) return error.TrustLimitReached;
    var atomic = try dir.createFileAtomic(io, file_name, .{ .replace = true });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, bytes);
    try atomic.file.sync(io);
    try atomic.replace(io);
}
