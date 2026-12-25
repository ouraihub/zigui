//! Search trial: only the project thread opens files, charges budgets and owns
//! result memory. Each in-flight slot has independent mutable PCRE2 state.
const std = @import("std");
const df = @import("zigui_dataflow");
const project = @import("../root.zig");
const search = @import("../search.zig");
const matcher = @import("autocode_syntax").search;
const width = 4;

const Slot = struct {
    compiled: matcher.Matcher,
    path: []const u8 = "",
    bytes: ?[]u8 = null,
    matches: search.Matches = .{},
    failure: ?project.Error = null,

    fn process(_: *anyopaque, token: *const df.Token, slot: *Slot) !*Slot {
        try token.check();
        // Publish cancellation as an ordered result. Throwing Canceled would
        // skip the item, so the coordinator could not reclaim the slot.
        slot.matches.scanLiteral(slot.bytes.?, slot.compiled) catch |err| {
            slot.failure = err;
        };
        return slot;
    }
};

pub const Pipeline = struct {
    const Block = df.TransformBlock(*Slot, *Slot);
    slots: [width]Slot = undefined,
    graph: df.Graph,
    block: *Block = undefined,
    allocator: std.mem.Allocator,
    collector: *search.Collector,
    stats: ?*search.RunStats,
    next: usize = 0,
    outstanding: usize = 0,
    retained: usize = 0,
    stopped: bool = false,

    pub fn init(self: *Pipeline, model: *project.Model, query: []const u8, options: matcher.Options, collector: *search.Collector, stats: ?*search.RunStats) project.Error!void {
        self.* = .{ .graph = .init(model.allocator, model.io), .allocator = model.allocator, .collector = collector, .stats = stats };
        var made: usize = 0;
        errdefer for (self.slots[0..made]) |*slot| slot.compiled.deinit();
        errdefer self.graph.deinit();
        for (&self.slots) |*slot| {
            slot.* = .{ .compiled = matcher.Matcher.init(query, options, collector.cancel) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.ReadFailed };
            made += 1;
        }
        self.block = Block.init(&self.graph, .{ .capacity = width, .max_concurrency = width, .ensure_ordered = true }, Slot.process, self) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.ReadFailed;
    }

    pub fn deinit(self: *Pipeline) void {
        self.graph.deinit();
        for (&self.slots) |*slot| {
            if (slot.bytes) |bytes| self.allocator.free(bytes);
            slot.compiled.deinit();
        }
    }

    pub fn makeRoom(self: *Pipeline) project.Error!bool {
        if (self.outstanding == width) try self.collect();
        return self.stopped;
    }

    /// Takes ownership even when admission fails.
    pub fn submit(self: *Pipeline, path: []const u8, bytes: []u8) project.Error!void {
        const slot = &self.slots[self.next];
        std.debug.assert(slot.bytes == null);
        slot.path = path;
        slot.bytes = bytes;
        slot.matches = .{};
        slot.failure = null;
        self.retained += bytes.len;
        if (self.stats) |s| s.peak_input_bytes = @max(s.peak_input_bytes, self.retained);
        self.block.input.post(slot) catch return error.ReadFailed;
        self.next = (self.next + 1) % width;
        self.outstanding += 1;
    }

    fn collect(self: *Pipeline) project.Error!void {
        const slot = self.block.output.receive(self.graph.io) catch |err| return switch (err) {
            error.Canceled => error.Canceled,
            error.Closed => error.ReadFailed,
        };
        if (slot.failure) |err| return err;
        const bytes = slot.bytes.?;
        self.stopped = try self.collector.merge(slot.path, bytes, &slot.matches);
        self.retained -= bytes.len;
        self.allocator.free(bytes);
        slot.bytes = null;
        self.outstanding -= 1;
    }

    pub fn finish(self: *Pipeline) project.Error!void {
        self.block.input.complete();
        while (!self.stopped and self.outstanding > 0) try self.collect();
    }
};

const t = std.testing;
fn open(tmp: t.TmpDir) !project.Model {
    try tmp.dir.createDirPath(t.io, ".git");
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    return project.Model.init(t.allocator, t.io, buf[0..try tmp.dir.realPath(t.io, &buf)], .{});
}

fn compare(model: *project.Model, query: []const u8, options: search.SearchOptions) !void {
    var sequential = try search.findWithOptions(model, query, null, options);
    defer sequential.deinit();
    var parallel = try search.run(.parallel, model, query, null, options, null);
    defer parallel.deinit();
    try t.expectEqual(sequential.limited, parallel.limited);
    try t.expectEqualDeep(sequential.hits, parallel.hits);
}

test "workspace search Dataflow matches checked serial order, UTF-8 context, truncation and cancellation" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "a", .data = "\xef\xbb\xbf界 Needle\r\nother" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "b", .data = "\xff" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "c", .data = "needle\x00" });
    var model = try open(tmp);
    defer model.deinit();
    try compare(&model, "needle", .{ .context_lines = 1 });
    try compare(&model, "nee.*e", .{ .match = .{ .regex = true } });
    try compare(&model, "", .{});
    var data: [7 * 42]u8 = undefined;
    for (0..42) |i| @memcpy(data[7 * i ..][0..7], "needle\n");
    for (0..10) |i| {
        var filename: [16]u8 = undefined;
        try tmp.dir.writeFile(t.io, .{ .sub_path = try std.fmt.bufPrint(&filename, "d{d}", .{i}), .data = &data });
    }
    try compare(&model, "needle", .{ .context_lines = 3 });
    var truncated = try search.run(.parallel, &model, "needle", null, .{ .context_lines = 3 }, null);
    defer truncated.deinit();
    try t.expectEqual(200, truncated.hits.len);
    try t.expect(truncated.limited);
    try t.expectEqual(2, truncated.hits[0].column);
    try t.expectEqualStrings("d4", truncated.hits[199].path);
    try compare(&model, "missing", .{});
    const flag: std.atomic.Value(bool) = .init(true);
    try t.expectError(error.Canceled, search.run(.parallel, &model, "needle", &flag, .{}, null));
}

test "workspace search aborts in-flight slots and leaves no borrowed bytes after joining" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var model = try open(tmp);
    defer model.deinit();
    var cancel: std.atomic.Value(bool) = .init(false);
    var result: project.SearchResult = .{ .arena = .init(t.allocator) };
    defer result.deinit();
    const compiled = try matcher.Matcher.init("needle", .{}, &cancel);
    defer compiled.deinit();
    var collector = search.Collector{ .result = &result, .cancel = &cancel, .compiled = compiled, .context_lines = 0 };
    var pipeline: Pipeline = undefined;
    try pipeline.init(&model, "needle", .{}, &collector, null);
    defer pipeline.deinit();
    for (0..width) |_| try pipeline.submit("file", try t.allocator.dupe(u8, "needle"));
    cancel.store(true, .release);
    try t.expectError(error.Canceled, pipeline.finish());
    try t.expectEqual(0, collector.count);
}

fn timed(comptime mode: @TypeOf(.enum_literal), model: *project.Model, stats: *search.RunStats) !i96 {
    const start = std.Io.Timestamp.now(t.io, .awake);
    var result = try search.run(mode, model, "needle", null, .{}, stats);
    defer result.deinit();
    try t.expectEqual(32, result.hits.len);
    return @intCast(start.durationTo(.now(t.io, .awake)).nanoseconds);
}

test "dataflow search benchmark" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var content: [32 * 1024]u8 = @splat('x');
    for (0..512) |i| content[i * 64 + 63] = '\n';
    @memcpy(content[0..6], "needle");
    for (0..32) |i| {
        var filename: [16]u8 = undefined;
        try tmp.dir.writeFile(t.io, .{ .sub_path = try std.fmt.bufPrint(&filename, "{d}.txt", .{i}), .data = &content });
    }
    var model = try open(tmp);
    defer model.deinit();
    try compare(&model, "needle", .{});
    var a: search.RunStats = .{};
    var b: search.RunStats = .{};
    var serial: [5]i96 = undefined;
    var parallel: [5]i96 = undefined;
    for (0..5) |i| {
        if (i % 2 == 0) serial[i] = try timed(.serial, &model, &a);
        parallel[i] = try timed(.parallel, &model, &b);
        if (i % 2 != 0) serial[i] = try timed(.serial, &model, &a);
    }
    std.mem.sort(i96, &serial, {}, std.sort.asc(i96));
    std.mem.sort(i96, &parallel, {}, std.sort.asc(i96));
    try t.expectEqual(content.len, a.peak_input_bytes);
    try t.expectEqual(width * content.len, b.peak_input_bytes);
    std.debug.print("search 32x32KiB median ns serial={d} parallel={d}; peak file bytes serial={d} parallel={d}\n", .{ serial[2], parallel[2], a.peak_input_bytes, b.peak_input_bytes });
}
