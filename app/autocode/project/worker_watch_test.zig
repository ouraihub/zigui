const std = @import("std");
const base = @import("zigui_base");
const ScanOperation = @import("root.zig").ScanOperation;
const Worker = @import("worker.zig").Worker;
const Update = @import("worker.zig").Update;
const events = @import("platform/windows/watcher.zig").events;
const Handle = std.os.windows.HANDLE;

const Wake = struct {
    fn wake(ptr: *anyopaque) void {
        _ = events.signal(ptr);
    }

    fn take(worker: *Worker, signal: Handle) !Update {
        if (events.wait(&.{signal}, 5000) == null) return error.WorkspaceUpdateTimedOut;
        return worker.take();
    }
};

test "workspace worker refreshes the tree and selected preview on nested changes" {
    const t = std.testing;
    const io = t.io;
    var logs = base.MemorySink.init(t.allocator, io);
    defer logs.deinit();
    const logger = base.Logger.init(logs.sink(), base.log.ioClock(&io), .info);
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.createDirPath(io, ".git");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/note.txt", .data = "before" });
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(io, &path);
    const ready = try events.create(true);
    defer events.close(ready);
    var worker: Worker = undefined;
    const operation = ScanOperation.start(logger, &io, .initial);
    const initial_context = operation.span.context();
    try worker.start(t.allocator, io, path[0..path_len], .{ .ptr = ready, .wakeFn = Wake.wake }, .{}, operation);
    defer worker.deinit();
    {
        var initial = try Wake.take(&worker, ready);
        defer initial.deinit(t.allocator);
        try t.expect(!initial.watch_failed);
        try t.expectEqual(initial_context, initial.tree.?.operation.span.context());
        var tree = try initial.tree.?.accept();
        initial.tree = null;
        defer tree.deinit();
        try t.expectEqualStrings("src/note.txt", tree.items()[2].id);
    }
    try worker.select("src/note.txt", 7);
    {
        var opened = try Wake.take(&worker, ready);
        defer opened.deinit(t.allocator);
        try t.expectEqual(@as(u64, 7), opened.generation);
        try t.expectEqualStrings("before", opened.preview.?.bytes);
    }
    try worker.search("BEfoRe", 11, .{});
    {
        var found = try Wake.take(&worker, ready);
        defer found.deinit(t.allocator);
        try t.expectEqual(@as(u64, 11), found.search_generation);
        var result = try (found.search orelse return error.WorkspaceSearchMissing);
        found.search = null; // Transfer just as the UI does.
        found.deinit(t.allocator);
        defer result.deinit();
        try t.expectEqual(@as(usize, 1), result.hits.len);
        try t.expectEqualStrings("src/note.txt", result.hits[0].path);
        try t.expectEqual(@as(usize, 0), result.hits[0].line);
        try t.expectEqualStrings("before", result.hits[0].excerpt);
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "src/note.txt", .data = "updated text" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/added.txt", .data = "new file" });
    // A single write can issue multiple notifications; wait for both effects, not an event count.
    var refreshed_preview = false;
    for (0..8) |_| {
        var update = try Wake.take(&worker, ready);
        defer update.deinit(t.allocator);
        try t.expect(!update.watch_failed);
        if (update.preview) |preview| {
            try t.expectEqual(@as(u64, 7), update.generation);
            refreshed_preview = preview == .bytes and std.mem.eql(u8, preview.bytes, "updated text");
        }
        if (update.tree) |*result| {
            try t.expectEqual(ScanOperation.Kind.watch, result.operation.kind);
            try t.expect(initial_context.trace != result.operation.span.trace);
            var tree = try result.accept();
            update.tree = null;
            defer tree.deinit();
            for (tree.items()) |entry| {
                if (refreshed_preview and std.mem.eql(u8, entry.id, "src/added.txt")) return;
            }
        }
    }
    return error.WorkspaceNotRefreshed;
}

test "workspace worker reports a real model failure once, on the initial scan trace" {
    const t = std.testing;
    const io = t.io;
    var logs = base.MemorySink.init(t.allocator, io);
    defer logs.deinit();
    const logger = base.Logger.init(logs.sink(), base.log.ioClock(&io), .info);
    const ready = try events.create(true);
    defer events.close(ready);
    const operation = ScanOperation.start(logger, &io, .initial);
    const initial_trace = operation.span.trace;
    {
        var worker: Worker = undefined;
        // A non-absolute root never reaches the filesystem.
        try worker.start(t.allocator, io, "private-invalid-root", .{ .ptr = ready, .wakeFn = Wake.wake }, .{}, operation);
        defer worker.deinit();
        var update = try Wake.take(&worker, ready);
        defer update.deinit(t.allocator);
        try t.expectError(error.InvalidRoot, update.tree.?.accept());
    }
    try t.expectEqual(@as(usize, 3), logs.lines.items.len);
    var trace_buf: [32]u8 = undefined;
    const trace = try std.fmt.bufPrint(&trace_buf, "\"trace\":\"{x:0>16}\"", .{@backingInt(initial_trace)});
    for (logs.lines.items) |line| {
        try t.expect(std.mem.indexOf(u8, line, trace) != null);
        try t.expect(std.mem.indexOf(u8, line, "private-invalid-root") == null);
    }
    try t.expect(std.mem.indexOf(u8, logs.lines.items[1], "\"phase\":\"model\"") != null);
    try t.expect(std.mem.indexOf(u8, logs.lines.items[2], "\"outcome\":\"failed\"") != null);
}
