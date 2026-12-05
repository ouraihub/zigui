//! Process-local mirror of the structured logger, bounded independently of disk rotation.
const std = @import("std");
const base = @import("zigui_base");
const Row = @import("autocode_shell").SettingsPage.LogViewer.Row;
const capacity = 2000;

pub const Sink = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    file: ?*base.DatedFileSink = null,
    rows: [capacity]?Row = @splat(null),
    next: usize = 0,
    count: usize = 0,

    pub fn init(a: std.mem.Allocator, io: std.Io) Sink {
        return .{ .allocator = a, .io = io };
    }

    pub fn deinit(self: *Sink) void {
        for (self.rows) |item| if (item) |row| self.allocator.free(row.raw);
        self.* = undefined;
    }

    /// Bind before sharing the logger. The file sink is borrowed; null still captures in memory.
    pub fn sink(self: *Sink, file: ?*base.DatedFileSink) base.log.Sink {
        self.file = file;
        return .{ .ptr = self, .vtable = &.{ .write = write } };
    }

    fn write(ptr: *anyopaque, record: *const base.log.Record) void {
        const self: *Sink = @ptrCast(@alignCast(ptr));
        var buf: [base.FileSink.max_line]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        base.log_text.write(record, &writer) catch return;
        const raw_len = writer.buffered().len;
        writer.writeByte('\n') catch return;
        if (self.file) |file| file.appendText(record.ts_ms, writer.buffered());
        const raw = self.allocator.dupe(u8, buf[0..raw_len]) catch return;
        const row = Row.fromRecord(record, raw);
        self.mutex.lockUncancelable(self.io);
        const previous = self.rows[self.next];
        self.rows[self.next] = row;
        self.next = (self.next + 1) % capacity;
        self.count = @min(capacity, self.count + 1);
        self.mutex.unlock(self.io);
        if (previous) |old| self.allocator.free(old.raw);
    }

    /// A newest-first snapshot independent of the ring's subsequent writes.
    pub fn recent(ptr: *anyopaque, a: std.mem.Allocator) std.mem.Allocator.Error![]const Row {
        const self: *Sink = @ptrCast(@alignCast(ptr));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const rows = try a.alloc(Row, self.count);
        errdefer a.free(rows);
        var copied: usize = 0;
        errdefer for (rows[0..copied]) |row| a.free(row.raw);
        for (rows, 0..) |*out, i| {
            out.* = try self.rows[(self.next + capacity - 1 - i) % capacity].?.cloneLive(a);
            copied += 1;
        }
        return rows;
    }
};

test "log viewer memory retains the newest records without logging when read" {
    const t = std.testing;
    var mirror: Sink = .init(t.allocator, t.io);
    defer mirror.deinit();
    const log: base.Logger = .{ .sink = mirror.sink(null) };
    for (0..capacity + 2) |i| log.info("app.log_viewer.test", .{ .sequence = i });
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const first = try Sink.recent(&mirror, arena.allocator());
    const second = try Sink.recent(&mirror, arena.allocator());
    try t.expectEqualStrings("[1970-01-01T00:00:00.000Z INF] app.log_viewer.test|sequence=2001", first[0].raw);
    try t.expectEqualStrings("[1970-01-01T00:00:00.000Z INF] app.log_viewer.test|sequence=2", first[first.len - 1].raw);
    try t.expectEqualStrings("app.log_viewer.test", first[0].event);
    try t.expectEqualDeep(first, second);
}

test "log viewer combines live and on-disk text without losing records that exceed the disk limit" {
    const t = std.testing;
    const Snapshot = @import("autocode_shell").SettingsPage.LogViewer.Snapshot;
    var dir = t.tmpDir(.{});
    defer dir.cleanup();
    var disk = base.DatedFileSink.open(t.io, dir.dir, "autocode", 14, 128);
    var mirror: Sink = .init(t.allocator, t.io);
    defer mirror.deinit();
    const log: base.Logger = .{ .sink = mirror.sink(&disk) };
    const trace: base.TraceId = @fromBackingInt(0x1234);
    log.err("app.search.failed", .{ .trace = trace, .outcome = base.log.safe("failed"), .code = base.Code.network, .elapsed_ms = @as(u64, 37) });
    log.info("app.search.started", .{ .detail = base.log.safe("long diagnostic value; " ++ "long diagnostic value; " ++ "long diagnostic value; " ++ "long diagnostic value; " ++ "long diagnostic value") });
    var snapshot: Snapshot = .init(t.allocator);
    defer snapshot.deinit();
    try snapshot.readDisk(t.io, dir.dir);
    try t.expectEqual(@as(usize, 1), snapshot.rows.items.len);
    const rows = try Sink.recent(&mirror, snapshot.arena.allocator());
    try t.expectEqualDeep(rows[1], snapshot.rows.items[0]);
    try snapshot.mergeMemory(rows);
    try t.expectEqual(@as(usize, 2), snapshot.rows.items.len);
    for (snapshot.rows.items) |row| {
        if (std.mem.eql(u8, row.event, "app.search.started")) break;
    } else return error.LiveRecordMissing;
}
