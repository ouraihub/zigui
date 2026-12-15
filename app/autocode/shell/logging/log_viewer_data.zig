//! Structured view of live records plus a bounded tail of text and legacy JSONL.
const std = @import("std");
const base = @import("zigui_base");
const text = base.log_text;
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const record_limit = 2000;
pub const tail_bytes = 256 * 1024;
const segment_limit = 4;
const panic_name = "autocode.panic.jsonl";

pub const Level = base.log.Level;
pub const Trace = u64;

pub const Outcome = enum { ok, failed, canceled, timeout };

/// Lifecycle classification is deliberately narrower than arbitrary event names. Start is only
/// assigned to the explicit operation-start forms emitted by app operations; terminal outcomes
/// provide the reliable end/error/cancel/timeout categories.
pub const Category = enum { start, end, @"error", cancel, timeout, other };

pub const Row = struct {
    raw: []const u8,
    // The surrounding file's time is used only to place malformed lines in the list.
    order_time: i64,
    ts: ?i64 = null,
    level: ?Level = null,
    event: []const u8 = "",
    trace: ?Trace = null,
    layer: []const u8 = "",
    outcome: ?Outcome = null,
    elapsed_ms: ?u64 = null,
    code: ?base.Code = null,

    pub fn malformed(row: Row) bool {
        return row.level == null or row.event.len == 0;
    }

    pub fn category(row: Row) Category {
        if (row.outcome) |outcome| return switch (outcome) {
            .ok => .end,
            .failed => .@"error",
            .canceled => .cancel,
            .timeout => .timeout,
        };
        const event = row.event;
        if (std.mem.endsWith(u8, event, ".started") or std.mem.endsWith(u8, event, "_started") or
            std.mem.endsWith(u8, event, ".submit")) return .start;
        if (std.mem.endsWith(u8, event, ".canceled") or std.mem.endsWith(u8, event, "_canceled") or
            std.mem.endsWith(u8, event, ".cancel") or std.mem.endsWith(u8, event, "_cancel")) return .cancel;
        if (std.mem.endsWith(u8, event, ".timeout") or std.mem.endsWith(u8, event, "_timeout")) return .timeout;
        if (std.mem.endsWith(u8, event, ".failed") or std.mem.endsWith(u8, event, "_failed") or
            std.mem.endsWith(u8, event, ".error") or std.mem.endsWith(u8, event, "_error")) return .@"error";
        return .other;
    }

    /// `raw` is the rendered text for search/export, not the source of live fields.
    pub fn fromRecord(record: *const base.log.Record, raw: []const u8) Row {
        const trace = text.traceId(record);
        const event = text.eventSlice(raw, record.event.len, trace != null);
        var row: Row = .{ .raw = raw, .order_time = record.ts_ms, .ts = record.ts_ms, .level = record.level, .event = event, .trace = trace, .layer = eventLayer(event) };
        for (record.fields) |field| switch (field.value) {
            .word => |value| if (std.mem.eql(u8, field.key, "outcome")) {
                row.outcome = std.meta.stringToEnum(Outcome, value);
            },
            .uint => |value| if (std.mem.eql(u8, field.key, "elapsed_ms")) {
                row.elapsed_ms = value;
            },
            .int => |value| if (value >= 0 and std.mem.eql(u8, field.key, "elapsed_ms")) {
                row.elapsed_ms = @intCast(value);
            },
            .code => |value| if (std.mem.eql(u8, field.key, "code")) {
                row.code = value;
            },
            else => {},
        };
        return row;
    }

    /// Live rows own only their raw line. Rebase slices when copying out of the ring.
    pub fn cloneLive(row: Row, a: Allocator) Allocator.Error!Row {
        var copy = row;
        copy.raw = try a.dupe(u8, row.raw);
        copy.event = text.eventSlice(copy.raw, row.event.len, row.trace != null);
        copy.layer = eventLayer(copy.event);
        return copy;
    }

    fn parseText(raw: []const u8, fallback_time: i64) Row {
        const bad: Row = .{ .raw = raw, .order_time = fallback_time };
        const h = text.parseHeader(raw) orelse return bad;
        var row: Row = .{ .raw = raw, .order_time = h.ts_ms, .ts = h.ts_ms, .level = h.level, .event = h.event, .trace = h.trace, .layer = eventLayer(h.event) };
        if (h.fields.len == 0) return row;
        var fields = std.mem.splitScalar(u8, h.fields, '|');
        while (fields.next()) |field| {
            const split = std.mem.indexOfScalar(u8, field, '=') orelse return bad;
            const key = field[0..split];
            const value = field[split + 1 ..];
            if (std.mem.eql(u8, key, "outcome")) row.outcome = std.meta.stringToEnum(Outcome, value);
            if (std.mem.eql(u8, key, "elapsed_ms")) row.elapsed_ms = parseDecimal(u64, value);
            if (std.mem.eql(u8, key, "code")) row.code = parseCode(value);
        }
        return row;
    }

    fn parse(a: Allocator, raw: []const u8, fallback_time: i64) Allocator.Error!Row {
        if (!std.unicode.utf8ValidateSlice(raw)) return .{ .raw = raw, .order_time = fallback_time };
        if (std.mem.startsWith(u8, raw, "[")) return parseText(raw, fallback_time);
        const Wire = struct {
            ts: ?i64 = null,
            level: ?Level = null,
            event: ?[]const u8 = null,
            trace: ?[]const u8 = null,
            outcome: ?[]const u8 = null,
            elapsed_ms: ?u64 = null,
            code: ?[]const u8 = null,
        };
        const value = std.json.parseFromSliceLeaky(Wire, a, raw, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{ .raw = raw, .order_time = fallback_time },
        };
        const event = value.event orelse "";
        return .{
            .raw = raw,
            .order_time = value.ts orelse fallback_time,
            .ts = value.ts,
            .level = value.level,
            .event = event,
            .trace = if (value.trace) |id| text.parseTrace(id) else null,
            .layer = eventLayer(event),
            .outcome = if (value.outcome) |value_text| std.meta.stringToEnum(Outcome, value_text) else null,
            .elapsed_ms = value.elapsed_ms,
            .code = if (value.code) |value_text| parseCode(value_text) else null,
        };
    }

    fn newerFirst(_: void, lhs: Row, rhs: Row) bool {
        return lhs.order_time > rhs.order_time;
    }
};

fn eventLayer(event: []const u8) []const u8 {
    return event[0 .. std.mem.indexOfScalar(u8, event, '.') orelse event.len];
}

fn parseCode(value: []const u8) ?base.Code {
    if (value.len < 5 or value[0] != 'E') return null;
    return @fromBackingInt(parseDecimal(u16, value[1..]) orelse return null);
}

fn parseDecimal(comptime T: type, value: []const u8) ?T {
    for (value) |ch| if (!std.ascii.isDigit(ch)) return null;
    return std.fmt.parseInt(T, value, 10) catch null;
}

pub const Filter = struct {
    query: []const u8 = "",
    trace: ?Trace = null,
    trace_invalid: bool = false,
    /// Permit the free-text query to match the first eight trace characters. This is separate
    /// from raw matching so short trace IDs are never searched accidentally.
    trace_short: bool = false,
    issues: bool = false,
    minimum: Level = .debug,
    category: ?Category = null,
    layer: ?[]const u8 = null,

    pub fn matches(f: Filter, row: Row) bool {
        // Keep unparsed records available for diagnosis; they have no severity.
        if (row.level) |level| if (@backingInt(level) < @backingInt(f.minimum)) return false;
        if (f.issues and row.level != .warn and row.level != .err) return false;
        if (f.trace_invalid or (f.trace != null and row.trace != f.trace)) return false;
        if (f.category) |category| if (row.category() != category) return false;
        if (f.layer) |layer| if (!std.ascii.eqlIgnoreCase(row.layer, layer)) return false;
        if (f.query.len == 0) return true;
        if (std.ascii.findIgnoreCase(row.raw, f.query) != null) return true;
        return f.trace_short and shortTraceMatches(row.trace, f.query);
    }
};

fn shortTraceMatches(trace: ?Trace, query: []const u8) bool {
    const id = trace orelse return false;
    if (query.len > 8) return false;
    var full: [16]u8 = undefined;
    _ = std.fmt.bufPrint(&full, "{x:0>16}", .{id}) catch return false;
    return std.ascii.eqlIgnoreCase(full[0..8], query);
}

pub const Snapshot = struct {
    arena: std.heap.ArenaAllocator,
    rows: std.ArrayList(Row) = .empty,
    /// A missing optional panic file is normal; an unreadable segment is not.
    partial: bool = false,

    pub fn init(a: Allocator) Snapshot {
        return .{ .arena = .init(a) };
    }

    pub fn deinit(self: *Snapshot) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn readDisk(self: *Snapshot, io: Io, dir: Io.Dir) Allocator.Error!void {
        // Panic is a separate stream; a busy ordinary log must not consume its read budget.
        const buffer = try self.arena.child_allocator.alloc(u8, tail_bytes);
        defer self.arena.child_allocator.free(buffer);
        try self.readSegment(io, dir, panic_name, buffer);

        const scan = dir.openDir(io, ".", .{ .iterate = true }) catch {
            self.partial = true;
            return;
        };
        defer scan.close(io);
        var it = scan.iterate();
        var newest: Segments = .{};
        while (true) {
            const entry = (it.next(io) catch {
                self.partial = true;
                break;
            }) orelse break;
            if (entry.kind == .file) newest.add(entry.name);
        }
        for (newest.names[0..newest.len]) |name| try self.readSegment(io, dir, name.slice(), buffer);
        // Each input yields at most record_limit rows. Keep only the most recent disk rows.
        std.mem.sort(Row, self.rows.items, {}, Row.newerFirst);
        self.rows.shrinkRetainingCapacity(@min(self.rows.items.len, record_limit));
    }

    fn readSegment(
        self: *Snapshot,
        io: Io,
        dir: Io.Dir,
        name: []const u8,
        buffer: []u8,
    ) Allocator.Error!void {
        const tail = readTail(io, dir, name, buffer) catch |err| {
            if (err != error.FileNotFound) self.partial = true;
            return;
        };
        const a = self.arena.allocator();
        // Starting from the newest line avoids allocating for the older end of a dense tail.
        var input = tail.lines;
        var after = tail.mtime;
        var count: usize = 0;
        while (input.len != 0 and count < record_limit) {
            const from = if (std.mem.lastIndexOfScalar(u8, input, '\n')) |split| split + 1 else 0;
            var line = input[from..];
            input = input[0..from -| 1];
            if (std.mem.endsWith(u8, line, "\r")) line = line[0 .. line.len - 1];
            if (line.len == 0) continue;
            const row = try Row.parse(a, try a.dupe(u8, line), after);
            after = row.order_time;
            try self.rows.append(a, row);
            count += 1;
        }
    }

    /// Merge a newest-first snapshot of this process's memory sink. Drop only the overlap
    /// between sources; multiple genuinely identical records in either source are kept.
    /// The snapshot borrows new rows and their strings, which must live in its arena or longer.
    pub fn mergeMemory(self: *Snapshot, records: []const Row) Allocator.Error!void {
        const a = self.arena.allocator();
        var overlap: std.StringHashMapUnmanaged(usize) = .empty;
        defer overlap.deinit(self.arena.child_allocator);
        for (self.rows.items) |row| {
            const slot = try overlap.getOrPut(self.arena.child_allocator, row.raw);
            if (!slot.found_existing) slot.value_ptr.* = 0;
            slot.value_ptr.* += 1;
        }
        for (records[0..@min(records.len, record_limit)]) |record| {
            if (overlap.getPtr(record.raw)) |count| if (count.* != 0) {
                count.* -= 1;
                continue;
            };
            try self.rows.append(a, record);
        }
        std.mem.sort(Row, self.rows.items, {}, Row.newerFirst);
    }

    /// Export the entire trace in this retained snapshot, regardless of the visible filters.
    pub fn traceText(self: *const Snapshot, a: Allocator, id: Trace) Allocator.Error![]const u8 {
        var output: std.ArrayList(u8) = .empty;
        errdefer output.deinit(a);
        var i = self.rows.items.len;
        while (i > 0) {
            i -= 1;
            const row = self.rows.items[i];
            if (row.trace != id) continue;
            if (output.items.len != 0) try output.append(a, '\n');
            try output.appendSlice(a, row.raw);
        }
        return output.toOwnedSlice(a);
    }
};

const Tail = struct { lines: []const u8, mtime: i64 };

fn readTail(io: Io, dir: Io.Dir, name: []const u8, buffer: []u8) !Tail {
    if ((try dir.statFile(io, name, .{ .follow_symlinks = false })).kind != .file)
        return error.NotRegularFile;
    const file = try dir.openFile(io, name, .{ .allow_directory = false, .follow_symlinks = false });
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file) return error.NotRegularFile;
    const start = stat.size -| buffer.len;
    const before: u8 = if (start == 0) '\n' else blk: {
        var prior: [1]u8 = undefined;
        if (try file.readPositionalAll(io, &prior, start - 1) != 1) return error.FileChanged;
        break :blk prior[0];
    };
    const len: usize = @intCast(stat.size - start);
    if (try file.readPositionalAll(io, buffer[0..len], start) != len) return error.FileChanged;
    return .{
        .lines = wholeLines(buffer[0..len], before == '\n'),
        .mtime = std.math.lossyCast(i64, @divFloor(stat.mtime.nanoseconds, std.time.ns_per_ms)),
    };
}

fn wholeLines(bytes: []const u8, starts_on_line: bool) []const u8 {
    const start = if (starts_on_line) 0 else (std.mem.indexOfScalar(u8, bytes, '\n') orelse return "") + 1;
    const last = std.mem.lastIndexOfScalar(u8, bytes[start..], '\n') orelse return "";
    return bytes[start..][0..last];
}

const SegmentName = struct {
    bytes: ["autocode.0000-00-00.trace.log.1".len]u8 = undefined,
    len: usize,

    fn slice(self: *const SegmentName) []const u8 {
        return self.bytes[0..self.len];
    }
};

const Segments = struct {
    names: [segment_limit]SegmentName = undefined,
    len: usize = 0,

    fn add(self: *Segments, name: []const u8) void {
        if (!isSegment(name)) return;
        var i: usize = 0;
        while (i < self.len and newerName(self.names[i].slice(), name)) : (i += 1) {}
        if (i == self.names.len) return;
        const n = @min(self.len + 1, self.names.len);
        std.mem.copyBackwards(SegmentName, self.names[i + 1 .. n], self.names[i .. n - 1]);
        self.names[i].len = name.len;
        @memcpy(self.names[i].bytes[0..name.len], name);
        self.len = n;
    }
};

fn isSegment(name: []const u8) bool {
    const prefix = "autocode.";
    if (!std.mem.startsWith(u8, name, prefix)) return false;
    const rest = name[prefix.len..];
    if (rest.len < 10 or text.parseDay(rest[0..10]) == null) return false;
    for ([_][]const u8{ ".trace.log", ".trace.log.1", ".log", ".log.1" }) |suffix| {
        if (std.mem.eql(u8, rest[10..], suffix)) return true;
    }
    return false;
}

fn newerName(lhs: []const u8, rhs: []const u8) bool {
    return switch (std.mem.order(u8, lhs[9..19], rhs[9..19])) {
        .gt => true,
        .lt => false,
        .eq => segmentRank(lhs) < segmentRank(rhs),
    };
}

fn segmentRank(name: []const u8) u2 {
    const legacy: u2 = if (std.mem.startsWith(u8, name[19..], ".trace.")) 0 else 2;
    return legacy + @intFromBool(std.mem.endsWith(u8, name, ".1"));
}

test "log viewer disk tail safely reads active, rotated and panic JSONL" {
    const t = std.testing;
    var temp = t.tmpDir(.{});
    defer temp.cleanup();
    const current = "{\"ts\":3,\"level\":\"info\",\"event\":\"app.current.read\"}";
    const rotated = "{\"ts\":1,\"level\":\"warn\",\"event\":\"app.rotated.read\"}";
    const panic = "{\"ts\":4,\"level\":\"err\",\"event\":\"app.panic.unhandled\"}";
    const incomplete = "{\"ts\":5,\"level\":\"err\",\"event\":\"app.unfinished.read\"}";
    const active = try temp.dir.createFile(t.io, "autocode.2026-10-02.log", .{});
    defer active.close(t.io);
    // The bounded window starts partway through an overlong first record, before a valid one.
    try active.writePositionalAll(t.io, "partial\n" ++ current ++ "\r\n" ++ incomplete, tail_bytes);
    try temp.dir.writeFile(t.io, .{ .sub_path = "autocode.2026-10-02.log.1", .data = rotated ++ "\ninvalid JSON\n" });
    try temp.dir.writeFile(t.io, .{ .sub_path = panic_name, .data = panic ++ "\n" });
    try temp.dir.writeFile(t.io, .{ .sub_path = "autocode.2026-10-99.log", .data = incomplete ++ "\n" });
    var s: Snapshot = .init(t.allocator);
    defer s.deinit();
    try s.readDisk(t.io, temp.dir);
    try t.expect(!s.partial);
    try t.expectEqual(@as(usize, 4), s.rows.items.len);
    try t.expectEqualStrings("invalid JSON", s.rows.items[0].raw); // Positioned by file mtime, not a parsed timestamp.
    try t.expect(s.rows.items[0].malformed());
    try t.expectEqualStrings(panic, s.rows.items[1].raw);
    try t.expectEqualStrings(current, s.rows.items[2].raw);
    try t.expectEqualStrings(rotated, s.rows.items[3].raw);
}

test "log viewer retains at most 2000 disk records and deduplicates only cross-source overlap" {
    const t = std.testing;
    var temp = t.tmpDir(.{});
    defer temp.cleanup();
    const old = "{\"ts\":1,\"level\":\"info\",\"event\":\"app.old.read\"}\n";
    const row = "{\"ts\":2,\"level\":\"info\",\"event\":\"app.new.read\"}";
    const line = row ++ "\n";
    const repeated: [record_limit][line.len]u8 = @splat(line.*);
    const file = try temp.dir.createFile(t.io, "autocode.2026-10-01.log", .{});
    defer file.close(t.io);
    try file.writePositionalAll(t.io, old, 0);
    try file.writePositionalAll(t.io, std.mem.asBytes(&repeated), old.len);
    var s: Snapshot = .init(t.allocator);
    defer s.deinit();
    try s.readDisk(t.io, temp.dir);
    try t.expectEqual(@as(usize, record_limit), s.rows.items.len);
    try t.expectEqualStrings(row, s.rows.items[record_limit - 1].raw);
    try s.mergeMemory(&.{s.rows.items[0]});
    try t.expectEqual(@as(usize, record_limit), s.rows.items.len);

    var memory: Snapshot = .init(t.allocator);
    defer memory.deinit();
    try memory.mergeMemory(&.{ s.rows.items[0], s.rows.items[0] });
    try t.expectEqual(@as(usize, 2), memory.rows.items.len);
}

test "log viewer recognizes a tail boundary immediately after a newline" {
    const t = std.testing;
    try t.expectEqualStrings("first\nsecond", wholeLines("first\nsecond\ntrailing", true));
    try t.expectEqualStrings("second", wholeLines("first\nsecond\ntrailing", false));
    try t.expectEqualStrings("", wholeLines("partial\ntrailing", false));
}
