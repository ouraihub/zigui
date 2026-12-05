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

/// Appends JSONL to `<name>.YYYY-MM-DD.log`. Retains the current UTC day and the
/// preceding `keep - 1` days. Each day has at most one additional `.log.1` segment.
/// Writers in separate processes share a lock file.
pub const DatedFileSink = struct {
    io: Io,
    dir: Io.Dir,
    /// File name prefix without a date or extension, e.g. `autocode`.
    name: []const u8,
    keep: usize,
    max_bytes: u64,
    mutex: Io.Mutex = .init,
    last_pruned_day: ?i64 = null,
    dropped: u32 = 0,

    pub const default_keep: usize = 14;

    /// Longest name this sink can generate: prefix plus `.YYYY-MM-DD.log.1`.
    pub const max_name = 160;

    /// `dir` and `name` are borrowed and must outlive the sink.
    pub fn open(io: Io, dir: Io.Dir, name: []const u8, keep: usize, max_bytes: u64) DatedFileSink {
        return .{ .io = io, .dir = dir, .name = name, .keep = keep, .max_bytes = max_bytes };
    }

    pub fn sink(s: *DatedFileSink) log.Sink {
        return .{ .ptr = s, .vtable = &.{ .write = write } };
    }

    fn write(p: *anyopaque, r: *const log.Record) void {
        const s: *DatedFileSink = @ptrCast(@alignCast(p));
        var buf: [FileSink.max_line]u8 = undefined;
        var w: Io.Writer = .fixed(&buf);
        log.writeJson(r, &w) catch return s.drop();
        w.writeByte('\n') catch return s.drop();
        const line = w.buffered();
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        var lock_buf: [max_name]u8 = undefined;
        const lock_name = std.fmt.bufPrint(&lock_buf, "{s}.lock", .{s.name}) catch return s.dropLocked();
        const lock = s.dir.createFile(s.io, lock_name, .{ .truncate = false, .lock = .exclusive, .lock_nonblocking = true }) catch return s.dropLocked();
        defer lock.close(s.io);
        const day = utcDay(r.ts_ms);
        s.append(day, line) catch return s.dropLocked();
        if (s.last_pruned_day != day) {
            s.prune(day) catch return;
            s.last_pruned_day = day;
        }
    }

    fn drop(s: *DatedFileSink) void {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        s.dropped += 1;
    }

    fn dropLocked(s: *DatedFileSink) void {
        s.dropped += 1;
    }

    fn append(s: *DatedFileSink, day: i64, line: []const u8) !void {
        if (line.len > s.max_bytes) return error.RecordTooLarge;
        var name_buf: [max_name]u8 = undefined;
        const path = try datedName(&name_buf, s.name, day, false);
        var file: ?Io.File = try s.dir.createFile(s.io, path, .{ .truncate = false });
        defer if (file) |f| f.close(s.io);
        var size = try file.?.length(s.io);
        if (size > s.max_bytes - line.len) {
            file.?.close(s.io);
            file = null;
            var old_buf: [max_name]u8 = undefined;
            const old = try datedName(&old_buf, s.name, day, true);
            try s.dir.rename(path, s.dir, old, s.io);
            file = try s.dir.createFile(s.io, path, .{ .truncate = false });
            size = 0;
        }
        try file.?.writePositionalAll(s.io, line, size);
    }

    fn prune(s: *DatedFileSink, day: i64) !void {
        if (s.keep == 0) return;
        const scan = try s.dir.openDir(s.io, ".", .{ .iterate = true });
        defer scan.close(s.io);
        var it = scan.iterate();
        while (try it.next(s.io)) |entry| {
            if (entry.kind != .file) continue;
            const candidate = parseDatedName(entry.name, s.name) orelse continue;
            if (candidate < day and day - candidate >= s.keep) s.dir.deleteFile(s.io, entry.name) catch {};
        }
    }
};

/// The UTC day of `ts_ms`, as days since the epoch.
fn utcDay(ts_ms: i64) i64 {
    return @divFloor(ts_ms, std.time.ms_per_day);
}

/// Renders `<name>.<YYYY-MM-DD>.log` (or `.log.1` when `rotated`) into `buf`.
fn datedName(buf: []u8, name: []const u8, day: i64, rotated: bool) ![]const u8 {
    if (day < 0 or day > epochDay(9999, 12, 31)) return error.InvalidLogDate;
    const epoch_day: std.time.epoch.EpochDay = .{ .day = @intCast(day) };
    const yd = epoch_day.calculateYearDay();
    const md = yd.calculateMonthDay();
    return std.fmt.bufPrint(buf, "{s}.{d:0>4}-{d:0>2}-{d:0>2}.log{s}", .{
        name,
        yd.year,
        @backingInt(md.month),
        @as(u32, md.day_index) + 1,
        if (rotated) @as([]const u8, ".1") else "",
    });
}

/// The UTC day encoded in `entry_name` if it is `<name>.<YYYY-MM-DD>.log[.1]`.
fn parseDatedName(entry_name: []const u8, name: []const u8) ?i64 {
    if (!std.mem.startsWith(u8, entry_name, name)) return null;
    const rest = entry_name[name.len..];
    if (rest.len != 15 and rest.len != 17) return null;
    if (rest[0] != '.' or rest[5] != '-' or rest[8] != '-') return null;
    if (!std.mem.eql(u8, rest[11..15], ".log")) return null;
    if (rest.len == 17 and !std.mem.eql(u8, rest[15..17], ".1")) return null;
    for ([_][]const u8{ rest[1..5], rest[6..8], rest[9..11] }) |digits| {
        for (digits) |digit| if (!std.ascii.isDigit(digit)) return null;
    }
    const year = std.fmt.parseInt(u16, rest[1..5], 10) catch return null;
    const month = std.fmt.parseInt(u8, rest[6..8], 10) catch return null;
    const dom = std.fmt.parseInt(u8, rest[9..11], 10) catch return null;
    if (year < 1970 or month < 1 or month > 12 or dom < 1) return null;
    if (dom > std.time.epoch.getDaysInMonth(year, @fromBackingInt(@as(u4, @intCast(month))))) return null;
    return epochDay(year, month, dom);
}

/// Days since the epoch for a civil date (Howard Hinnant's `days_from_civil`).
fn epochDay(year: u16, month: u8, dom: u8) i64 {
    const y: i64 = @as(i64, year) - @as(i64, @intFromBool(month <= 2));
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const m: i64 = month;
    const doy = @divFloor(153 * (m - if (m > 2) @as(i64, 3) else -9) + 2, 5) + @as(i64, dom) - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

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

test "logger copies share live filtering without widening a stricter local filter" {
    var m = MemorySink.init(testing.allocator, testing.io);
    defer m.deinit();
    var threshold = std.atomic.Value(u8).init(@backingInt(log.Level.info));
    var logger = log.Logger.init(m.sink(), fixedClock(), .debug);
    logger.shared_min_level = &threshold;
    var restricted = logger;
    restricted.min_level = .warn;
    const copied = logger;
    copied.debug("test.logger.filtered_debug", .{});
    threshold.store(@backingInt(log.Level.debug), .monotonic);
    copied.debug("test.logger.live_debug", .{});
    restricted.info("test.logger.filtered_info", .{});
    threshold.store(@backingInt(log.Level.info), .monotonic);
    copied.debug("test.logger.filtered_again", .{});
    try testing.expectEqual(@as(usize, 1), m.lines.items.len);
    try testing.expect(std.mem.find(u8, m.lines.items[0], "test.logger.live_debug") != null);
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

test "dated logs rotate within a UTC day and expire by age without touching other files" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fs = DatedFileSink.open(testing.io, tmp.dir, "app", 14, 100);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "app.2024-02-30.log", .data = "keep" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "app.log", .data = "legacy" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "other.2024-02-29.log", .data = "keep" });
    var record: log.Record = .{ .ts_ms = epochDay(2024, 2, 29) * std.time.ms_per_day, .level = .info, .event = "test.file.first", .fields = &.{} };
    fs.sink().write(&record);
    record.event = "test.file.second";
    fs.sink().write(&record);
    record.event = "test.file.third";
    fs.sink().write(&record);
    const previous = try tmp.dir.readFileAlloc(testing.io, "app.2024-02-29.log.1", testing.allocator, .limited(100));
    defer testing.allocator.free(previous);
    try testing.expectEqualStrings("{\"ts\":1709164800000,\"level\":\"info\",\"event\":\"test.file.second\"}\n", previous);
    record.ts_ms += std.time.ms_per_day;
    fs.sink().write(&record);
    record.ts_ms += 12 * std.time.ms_per_day;
    fs.sink().write(&record);
    try tmp.dir.access(testing.io, "app.2024-02-29.log", .{});
    record.ts_ms += std.time.ms_per_day;
    fs.sink().write(&record);
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "app.2024-02-29.log", .{}));
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "app.2024-02-29.log.1", .{}));
    for ([_][]const u8{ "app.2024-03-01.log", "app.2024-03-13.log", "app.2024-03-14.log", "app.2024-02-30.log", "other.2024-02-29.log", "app.log" }) |name| {
        try tmp.dir.access(testing.io, name, .{});
    }
    try testing.expectEqual(@as(u32, 0), fs.dropped);
}
