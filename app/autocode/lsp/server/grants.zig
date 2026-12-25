//! Local process decisions, separate from the extension inventory and user settings.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const name = "language-server-grants.json";
const max_bytes = 4 * 1024 * 1024;

pub const Key = struct {
    source: []const u8,
    server: []const u8,
    workspace: []const u8,
    program: []const u8,
    sha256: [64]u8,
    invocation: [64]u8,
};
pub const Decision = enum { allow, deny };
const Record = struct { key: Key, decision: Decision, at: i64 };

fn read(a: Allocator, io: Io, dir: Io.Dir) ![]const Record {
    const file = dir.openFile(io, name, .{ .follow_symlinks = false, .allow_directory = false }) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    defer file.close(io);
    var buffer: [8192]u8 = undefined;
    var reader = file.reader(io, &buffer);
    const bytes = try reader.interface.allocRemaining(a, .limited(max_bytes));
    return std.json.parseFromSliceLeaky([]const Record, a, bytes, .{});
}

fn equals(x: Key, y: Key) bool {
    const eql = std.mem.eql;
    return eql(u8, x.source, y.source) and eql(u8, x.server, y.server) and
        eql(u8, x.workspace, y.workspace) and eql(u8, x.program, y.program) and
        eql(u8, &x.sha256, &y.sha256) and eql(u8, &x.invocation, &y.invocation);
}

pub fn lookup(gpa: Allocator, io: Io, dir: Io.Dir, key: Key) !?Decision {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    for (try read(arena.allocator(), io, dir)) |record| {
        if (equals(record.key, key)) return record.decision;
    }
    return null;
}

pub fn save(gpa: Allocator, io: Io, dir: Io.Dir, key: Key, decision: Decision) !void {
    return update(gpa, io, dir, key.source, .{
        .key = key,
        .decision = decision,
        .at = Io.Timestamp.now(io, .real).toSeconds(),
    });
}

pub fn revoke(gpa: Allocator, io: Io, dir: Io.Dir, source: []const u8) !void {
    return update(gpa, io, dir, source, null);
}

fn update(gpa: Allocator, io: Io, dir: Io.Dir, source: []const u8, replacement: ?Record) !void {
    const lock = try dir.createFile(io, "language-server-grants.lock", .{
        .truncate = false,
        .lock = .exclusive,
        .lock_nonblocking = true,
        .resolve_beneath = true,
    });
    defer lock.close(io);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var records: std.ArrayList(Record) = .empty;
    for (try read(a, io, dir)) |record| {
        if (replacement) |new| {
            if (equals(record.key, new.key)) continue;
        } else if (std.mem.eql(u8, source, record.key.source)) continue;
        try records.append(a, record);
    }
    if (replacement) |record| try records.append(a, record);
    const bytes = try std.json.Stringify.valueAlloc(a, records.items, .{});
    if (bytes.len >= max_bytes) return error.GrantLimitReached;
    var atomic = try dir.createFileAtomic(io, name, .{ .replace = true });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, bytes);
    try atomic.file.sync(io);
    try atomic.replace(io);
}

test "decisions bind the workspace, executable bytes, and invocation; revoke forgets both" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const key: Key = .{
        .source = "zig",
        .server = "zls",
        .workspace = "root",
        .program = "zls.exe",
        .sha256 = @splat('a'),
        .invocation = @splat('b'),
    };
    try save(t.allocator, t.io, tmp.dir, key, .allow);
    var other = key;
    other.workspace = "elsewhere";
    try t.expectEqual(null, try lookup(t.allocator, t.io, tmp.dir, other));
    other = key;
    other.sha256[0] = 'c';
    try t.expectEqual(null, try lookup(t.allocator, t.io, tmp.dir, other));
    other = key;
    other.invocation[0] = 'c';
    try save(t.allocator, t.io, tmp.dir, other, .deny);
    try t.expectEqual(.allow, (try lookup(t.allocator, t.io, tmp.dir, key)).?);
    try t.expectEqual(.deny, (try lookup(t.allocator, t.io, tmp.dir, other)).?);
    try revoke(t.allocator, t.io, tmp.dir, "zig");
    try t.expectEqual(null, try lookup(t.allocator, t.io, tmp.dir, key));
    try t.expectEqual(null, try lookup(t.allocator, t.io, tmp.dir, other));
}
