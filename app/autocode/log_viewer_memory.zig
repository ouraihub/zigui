//! Process-local mirror of the structured logger, bounded independently of disk rotation.
const std = @import("std");
const base = @import("zigui_base");
const capacity = 2000;

pub const Sink = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    file: ?base.log.Sink = null,
    lines: [capacity]?[]u8 = @splat(null),
    next: usize = 0,
    count: usize = 0,

    pub fn init(a: std.mem.Allocator, io: std.Io) Sink {
        return .{ .allocator = a, .io = io };
    }

    pub fn deinit(self: *Sink) void {
        for (self.lines) |item| if (item) |line| self.allocator.free(line);
        self.* = undefined;
    }

    /// Bind before sharing the logger. The file sink is borrowed; null still captures in memory.
    pub fn sink(self: *Sink, file: ?base.log.Sink) base.log.Sink {
        self.file = file;
        return .{ .ptr = self, .vtable = &.{ .write = write } };
    }

    fn write(ptr: *anyopaque, record: *const base.log.Record) void {
        const self: *Sink = @ptrCast(@alignCast(ptr));
        if (self.file) |file| file.write(record);
        var buf: [base.FileSink.max_line - 1]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        base.log.writeJson(record, &writer) catch return;
        const line = self.allocator.dupe(u8, writer.buffered()) catch return;
        self.mutex.lockUncancelable(self.io);
        const previous = self.lines[self.next];
        self.lines[self.next] = line;
        self.next = (self.next + 1) % capacity;
        self.count = @min(capacity, self.count + 1);
        self.mutex.unlock(self.io);
        if (previous) |old| self.allocator.free(old);
    }

    /// A newest-first snapshot independent of the ring's subsequent writes.
    pub fn recent(ptr: *anyopaque, a: std.mem.Allocator) std.mem.Allocator.Error![]const []const u8 {
        const self: *Sink = @ptrCast(@alignCast(ptr));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const lines = try a.alloc([]const u8, self.count);
        errdefer a.free(lines);
        var copied: usize = 0;
        errdefer for (lines[0..copied]) |line| a.free(line);
        for (lines, 0..) |*out, i| {
            out.* = try a.dupe(u8, self.lines[(self.next + capacity - 1 - i) % capacity].?);
            copied += 1;
        }
        return lines;
    }
};

test "log viewer memory retains the newest records without logging when read" {
    const t = std.testing;
    var mirror: Sink = .init(t.allocator, t.io);
    defer mirror.deinit();
    var disk: base.MemorySink = .init(t.allocator, t.io);
    defer disk.deinit();
    const log: base.Logger = .{ .sink = mirror.sink(disk.sink()) };
    for (0..capacity + 2) |i| log.info("app.log_viewer.test", .{ .sequence = i });
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const first = try Sink.recent(&mirror, arena.allocator());
    const second = try Sink.recent(&mirror, arena.allocator());
    try t.expectEqualStrings(disk.lines.items[capacity + 1], first[0]);
    try t.expectEqualStrings(disk.lines.items[2], first[first.len - 1]);
    try t.expectEqualDeep(first, second);
    try t.expectEqual(@as(usize, capacity + 2), disk.lines.items.len);
}
