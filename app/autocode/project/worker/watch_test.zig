const std = @import("std");
const base = @import("zigui_base");
const ScanOperation = @import("../root.zig").ScanOperation;
const Worker = @import("worker.zig").Worker;
const Update = @import("worker.zig").Update;
const events = @import("../platform/windows/watcher.zig").events;
const Handle = std.os.windows.HANDLE;

const Wake = struct {
    fn wake(ptr: *anyopaque) void {
        _ = events.signal(ptr);
    }

    fn take(worker: *Worker, signal: Handle) !Update {
        const deadline = std.Io.Timestamp.now(worker.io, .awake).addDuration(.fromSeconds(5));
        while (std.Io.Timestamp.now(worker.io, .awake).nanoseconds < deadline.nanoseconds) {
            if (events.wait(&.{signal}, 5000) == null) break;
            const update = worker.take();
            // A wake posted during a take can refer to results already consumed by that take.
            if (update.preview != null or update.git != null or update.tree != null or update.branch != null or
                update.search != null or update.watch_failed) return update;
            var empty = update;
            empty.deinit(worker.allocator);
        }
        return error.WorkspaceUpdateTimedOut;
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
    try worker.start(t.allocator, io, path[0..path_len], .{ .ptr = ready, .wakeFn = Wake.wake }, .{}, operation, false);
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
    for (0..8) |attempt| {
        var found = try Wake.take(&worker, ready);
        defer found.deinit(t.allocator);
        if (found.search) |search| {
            try t.expectEqual(@as(u64, 11), found.search_generation);
            var result = try search;
            found.search = null;
            defer result.deinit();
            try t.expectEqual(@as(usize, 1), result.hits.len);
            try t.expectEqualStrings("src/note.txt", result.hits[0].path);
            try t.expectEqual(@as(usize, 0), result.hits[0].line);
            try t.expectEqualStrings("before", result.hits[0].excerpt);
            break;
        }
        if (attempt == 7) return error.WorkspaceSearchMissing;
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "src/note.txt", .data = "updated text" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/added.txt", .data = "new file" });
    // A single write can issue multiple notifications; wait for both effects, not an event count.
    var refreshed_preview = false;
    var refreshed_tree = false;
    for (0..8) |_| {
        var update = try Wake.take(&worker, ready);
        defer update.deinit(t.allocator);
        try t.expect(!update.watch_failed);
        if (update.preview) |preview| {
            try t.expectEqual(@as(u64, 7), update.generation);
            refreshed_preview = refreshed_preview or (preview == .bytes and std.mem.eql(u8, preview.bytes, "updated text"));
        }
        if (update.tree) |*result| {
            try t.expectEqual(ScanOperation.Kind.watch, result.operation.kind);
            try t.expect(initial_context.trace != result.operation.span.trace);
            var tree = try result.accept();
            update.tree = null;
            defer tree.deinit();
            for (tree.items()) |entry| if (std.mem.eql(u8, entry.id, "src/added.txt")) {
                refreshed_tree = true;
                break;
            };
        }
        if (refreshed_tree and refreshed_preview) return;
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
        try worker.start(t.allocator, io, "private-invalid-root", .{ .ptr = ready, .wakeFn = Wake.wake }, .{}, operation, false);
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

test "workspace worker restores a preview before tree and Git and recovers from a missing file" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".git");
    try tmp.dir.writeFile(io, .{ .sub_path = ".git/HEAD", .data = "ref: refs/heads/main\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "note.txt", .data = "restored text" });
    try tmp.dir.writeFile(io, .{ .sub_path = "excluded.txt", .data = "must not be previewed" });
    try tmp.dir.writeFile(io, .{ .sub_path = "next.txt", .data = "next selection" });
    var storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = storage[0..try tmp.dir.realPath(io, &storage)];
    const ready = try events.create(true);
    defer events.close(ready);
    for ([_][]const u8{ "note.txt", "missing.txt", "excluded.txt" }, 1..) |path, generation| {
        var worker: Worker = undefined;
        try worker.start(t.allocator, io, root, .{ .ptr = ready, .wakeFn = Wake.wake }, .{
            .exclusions = &.{"excluded.txt"},
            .git_diff = false,
            .git_status = false,
        }, ScanOperation.start(.disabled, &io, .initial), true);
        defer worker.deinit();
        try worker.select(path, generation);
        try t.expect(worker.finishStartupSelection(true));
        {
            var preview = try Wake.take(&worker, ready);
            defer preview.deinit(t.allocator);
            try t.expect(preview.tree == null and preview.branch == null);
            try t.expectEqual(@as(u64, generation), preview.generation);
            switch (generation) {
                1 => try t.expectEqualStrings("restored text", preview.preview.?.bytes),
                2 => try t.expectEqual(error.FileNotFound, preview.preview.?.failure),
                else => try t.expectEqual(error.NotFile, preview.preview.?.failure),
            }
        }
        // Select again before acknowledging. The initial preview must not be replayed.
        try worker.select("next.txt", 9);
        worker.releaseStartupScan();
        var tree = false;
        var branch = false;
        var latest = false;
        for (0..8) |_| {
            var update = try Wake.take(&worker, ready);
            defer update.deinit(t.allocator);
            if (update.tree) |*result| {
                var snapshot = try result.accept();
                update.tree = null;
                defer snapshot.deinit();
                try t.expect(latest or (update.preview != null and update.generation == 9));
                tree = true;
            }
            if (update.branch) |value| {
                try t.expectEqualStrings("main", value.name().?);
                branch = true;
            }
            if (update.preview) |preview| {
                try t.expectEqual(@as(u64, 9), update.generation);
                try t.expectEqualStrings("next selection", preview.bytes);
                latest = true;
            }
            if (tree and branch and latest) break;
        }
        try t.expect(tree and branch and latest);
    }
}
