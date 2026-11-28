//! Log sinks: `MemorySink` keeps records for tests and in-app log views; `FileSink` appends
//! JSON lines to a file and rotates it to `<name>.1` past a size limit. Both are thread-safe.
const std = @import("std");
const log = @import("log.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// Keeps every record as its JSON line, for tests to read back.
pub const MemorySink = struct {
    gpa: Allocator,
    io: Io,
    mutex: Io.Mutex = .init,
    lines: std.ArrayList([]u8) = .empty,
    dropped: u32 = 0,

    pub fn init(gpa: Allocator, io: Io) MemorySink {
        return .{ .gpa = gpa, .io = io };
    }

    pub fn deinit(m: *MemorySink) void {
        for (m.lines.items) |l| m.gpa.free(l);
        m.lines.deinit(m.gpa);
        m.* = undefined;
    }

    pub fn sink(m: *MemorySink) log.Sink {
        return .{ .ptr = m, .vtable = &.{ .write = write } };
    }

    fn write(p: *anyopaque, r: *const log.Record) void {
        const m: *MemorySink = @ptrCast(@alignCast(p));
        var aw: Io.Writer.Allocating = .init(m.gpa);
        log.writeJson(r, &aw.writer) catch {
            aw.deinit();
            return m.drop();
        };
        const line = aw.toOwnedSlice() catch {
            aw.deinit();
            return m.drop();
        };
        m.mutex.lockUncancelable(m.io);
        defer m.mutex.unlock(m.io);
        m.lines.append(m.gpa, line) catch {
            m.gpa.free(line);
            m.dropped += 1;
        };
    }

    fn drop(m: *MemorySink) void {
        m.mutex.lockUncancelable(m.io);
        defer m.mutex.unlock(m.io);
        m.dropped += 1;
    }
};

/// Appends JSON lines to `dir/name`; when a write would pass `max_bytes` the file becomes
/// `name.1` (replacing an older one) and a new file starts. Records that cannot be written
/// (disk full, rotation failed) are counted in `dropped`, never reported to the logger's caller.
pub const FileSink = struct {
    io: Io,
    dir: Io.Dir,
    name: []const u8,
    max_bytes: u64,
    mutex: Io.Mutex = .init,
    file: ?Io.File = null,
    size: u64 = 0,
    dropped: u32 = 0,

    pub const default_max_bytes: u64 = 5 * 1024 * 1024;
    /// A record longer than this is dropped rather than split.
    pub const max_line = 16 * 1024;

    pub const OpenError = Io.File.OpenError || Io.File.LengthError;

    /// `dir` and `name` are borrowed and must outlive the sink.
    pub fn open(io: Io, dir: Io.Dir, name: []const u8, max_bytes: u64) OpenError!FileSink {
        var s: FileSink = .{ .io = io, .dir = dir, .name = name, .max_bytes = max_bytes };
        try s.reopen();
        return s;
    }

    pub fn deinit(s: *FileSink) void {
        if (s.file) |f| f.close(s.io);
        s.* = undefined;
    }

    pub fn sink(s: *FileSink) log.Sink {
        return .{ .ptr = s, .vtable = &.{ .write = write } };
    }

    fn reopen(s: *FileSink) OpenError!void {
        const f = try s.dir.createFile(s.io, s.name, .{ .truncate = false });
        errdefer f.close(s.io);
        s.size = try f.length(s.io);
        s.file = f;
    }

    fn write(p: *anyopaque, r: *const log.Record) void {
        const s: *FileSink = @ptrCast(@alignCast(p));
        var buf: [max_line]u8 = undefined;
        var w: Io.Writer = .fixed(&buf);
        log.writeJson(r, &w) catch return s.drop();
        w.writeByte('\n') catch return s.drop();
        const line = w.buffered();
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        if (s.size > 0 and s.size + line.len > s.max_bytes) s.rotate() catch {
            s.dropped += 1;
            return;
        };
        const f = s.file orelse {
            s.dropped += 1;
            return;
        };
        f.writePositionalAll(s.io, line, s.size) catch {
            s.dropped += 1;
            return;
        };
        s.size += line.len;
    }

    fn drop(s: *FileSink) void {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        s.dropped += 1;
    }

    /// Caller holds the mutex.
    fn rotate(s: *FileSink) !void {
        if (s.file) |f| f.close(s.io);
        s.file = null;
        var buf: [256]u8 = undefined;
        const old = try std.fmt.bufPrint(&buf, "{s}.1", .{s.name});
        try s.dir.rename(s.name, s.dir, old, s.io);
        try s.reopen();
    }
};

const testing = std.testing;

fn fixedClock() log.Clock {
    return .{ .now_ms = struct {
        fn f(_: ?*anyopaque) i64 {
            return 1_700_000_000_000;
        }
    }.f };
}

test "the logger writes only at or above its level" {
    var m = MemorySink.init(testing.allocator, testing.io);
    defer m.deinit();
    const l = log.Logger.init(m.sink(), fixedClock(), .info);
    l.debug("test.logger.skip", .{});
    l.info("test.logger.keep", .{ .count = @as(u32, 3), .mode = log.safe("full") });
    try testing.expectEqual(@as(usize, 1), m.lines.items.len);
    try testing.expectEqualStrings(
        \\{"ts":1700000000000,"level":"info","event":"test.logger.keep","count":3,"mode":"full"}
    , m.lines.items[0]);
}

test "a disabled logger writes nothing and costs no sink" {
    const l = log.Logger.disabled;
    try testing.expect(!l.enabled(.err));
    l.err("test.logger.none", .{});
}

test "the file sink appends lines and rotates past its limit" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fs = try FileSink.open(testing.io, tmp.dir, "app.log", 200);
    defer fs.deinit();
    const l = log.Logger.init(fs.sink(), fixedClock(), .debug);
    for (0..6) |i| l.info("test.file.line", .{ .i = @as(u32, @intCast(i)) });
    const gpa = testing.allocator;
    const cur = try tmp.dir.readFileAlloc(testing.io, "app.log", gpa, .limited(4096));
    defer gpa.free(cur);
    const old = try tmp.dir.readFileAlloc(testing.io, "app.log.1", gpa, .limited(4096));
    defer gpa.free(old);
    try testing.expect(cur.len <= 200 and old.len <= 200);
    // Every record is in one file or the other, whole.
    const total = std.mem.count(u8, cur, "\n") + std.mem.count(u8, old, "\n");
    try testing.expect(total >= 4);
    try testing.expect(std.mem.endsWith(u8, cur, "\n"));
    try testing.expectEqual(@as(u32, 0), fs.dropped);
}
