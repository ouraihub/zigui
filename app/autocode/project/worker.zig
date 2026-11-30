//! One Windows worker owns scanning, preview reads, text search and the directory watcher.
const std = @import("std");
const base = @import("zigui_base");
const project = @import("root.zig");
const text_search = @import("search.zig");
const git = @import("git.zig");
const native = @import("platform/windows/watcher.zig");
const events = native.events;
const Allocator = std.mem.Allocator;
const Handle = std.os.windows.HANDLE;
const max_image_bytes = 16 * 1024 * 1024;

fn imagePath(path: []const u8) bool {
    return std.ascii.eqlIgnoreCase(std.Io.Dir.path.extension(path), ".png");
}

pub const Preview = union(enum) {
    bytes: []u8,
    binary: []u8,
    failure: project.Error,
};

/// Results transfer ownership to the UI in `take`.
pub const Update = struct {
    tree: ?project.Error!project.Snapshot = null,
    preview: ?Preview = null,
    generation: u64 = 0,
    git: ?git.Error![]git.Mark = null,
    git_generation: u64 = 0,
    search: ?project.Error!project.SearchResult = null,
    search_generation: u64 = 0,
    watch_failed: bool = false,

    pub fn deinit(self: *Update, allocator: Allocator) void {
        if (self.tree) |tree| {
            if (tree) |value| {
                var snapshot = value;
                snapshot.deinit();
            } else |_| {}
        }
        if (self.preview) |p| switch (p) {
            .bytes, .binary => |bytes| allocator.free(bytes),
            .failure => {},
        };
        if (self.git) |result| if (result) |marks| allocator.free(marks) else |_| {};
        self.clearSearch();
        self.* = .{};
    }

    fn clearSearch(self: *Update) void {
        if (self.search) |result| {
            if (result) |value| {
                var owned = value;
                owned.deinit();
            } else |_| {}
            self.search = null;
            self.search_generation = 0;
        }
    }
};

pub const Worker = struct {
    allocator: Allocator,
    io: std.Io,
    waker: base.Waker,
    path: []const u8,
    thread: std.Thread,
    request_event: Handle,
    canceled: std.atomic.Value(bool) = .init(false),
    search_canceled: std.atomic.Value(bool) = .init(false),
    // Protects request slots and coalesced results; no I/O under this lock.
    mutex: std.Io.Mutex = .init,
    request: ?Request = null,
    search_request: ?SearchRequest = null,
    search_failure: ?project.Error = null,
    pending: Update = .{},

    const Request = struct { path: []u8, generation: u64 };
    const SearchRequest = struct {
        query: [project.max_search_query]u8 = undefined,
        len: usize,
        generation: u64,
        options: text_search.SearchOptions,
    };

    /// The absolute workspace path is borrowed until shutdown; keep `self` pinned.
    pub fn start(
        self: *Worker,
        allocator: Allocator,
        io: std.Io,
        path: []const u8,
        waker: base.Waker,
    ) (std.Thread.SpawnError || error{WatchFailed})!void {
        const ready = try events.create(true);
        errdefer events.close(ready);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .waker = waker,
            .path = path,
            .request_event = ready,
            .thread = undefined,
        };
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    /// Copies the latest selection. Work already in flight carries its original generation.
    pub fn select(self: *Worker, path: []const u8, generation: u64) Allocator.Error!void {
        const owned = try self.allocator.dupe(u8, path);
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.request) |old| self.allocator.free(old.path);
            self.request = .{ .path = owned, .generation = generation };
        }
        _ = events.signal(self.request_event);
    }

    /// Queues a copy of the newest query and supersedes older search work, not preview work.
    pub fn search(self: *Worker, query: []const u8, generation: u64, options: text_search.SearchOptions) !void {
        try text_search.validateQuery(query);
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.search_failure) |err| return err;
            self.search_canceled.store(true, .release);
            self.pending.clearSearch();
            self.search_request = .{ .len = query.len, .generation = generation, .options = options };
            @memcpy(self.search_request.?.query[0..query.len], query);
        }
        _ = events.signal(self.request_event);
    }

    /// Drops queued and unpublished results and cooperatively stops an active search.
    pub fn cancelSearch(self: *Worker) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.search_canceled.store(true, .release);
        self.search_request = null;
        self.pending.clearSearch();
    }

    pub fn take(self: *Worker) Update {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const update = self.pending;
        self.pending = .{};
        return update;
    }

    pub fn deinit(self: *Worker) void {
        self.canceled.store(true, .release);
        self.cancelSearch();
        _ = events.signal(self.request_event);
        self.thread.join();
        events.close(self.request_event);
        if (self.request) |old| self.allocator.free(old.path);
        self.pending.deinit(self.allocator);
        self.* = undefined;
    }

    fn publish(self: *Worker, update: Update) void {
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            var old: Update = .{};
            if (update.tree) |tree| {
                old.tree = self.pending.tree;
                self.pending.tree = tree;
            }
            if (update.preview) |p| {
                old.preview = self.pending.preview;
                self.pending.preview = p;
                self.pending.generation = update.generation;
            }
            if (update.git) |marks| {
                old.git = self.pending.git;
                self.pending.git = marks;
                self.pending.git_generation = update.git_generation;
            }
            self.pending.watch_failed = self.pending.watch_failed or update.watch_failed;
            old.deinit(self.allocator);
        }
        self.waker.wake();
    }

    fn takeRequest(self: *Worker) ?Request {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const request = self.request;
        self.request = null;
        return request;
    }

    fn takeSearchRequest(self: *Worker) ?SearchRequest {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.canceled.load(.acquire)) return null;
        const request = self.search_request orelse return null;
        self.search_request = null;
        // Only this thread clears the flag, after finishing the previous request.
        self.search_canceled.store(false, .release);
        return request;
    }

    fn publishSearch(self: *Worker, result: project.Error!project.SearchResult, generation: u64) void {
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.canceled.load(.acquire) or self.search_canceled.load(.acquire)) {
                var stale: Update = .{ .search = result };
                stale.clearSearch();
                return;
            }
            self.pending.search = result;
            self.pending.search_generation = generation;
        }
        self.waker.wake();
    }

    // Called before publishing a terminal model or wait failure, which already wakes the UI.
    fn failSearch(self: *Worker, err: project.Error) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.search_failure = err;
        if (self.search_request) |request| {
            self.pending.search = err;
            self.pending.search_generation = request.generation;
            self.search_request = null;
        }
    }

    fn run(self: *Worker) void {
        var model = project.Model.init(self.allocator, self.io, self.path, .{}) catch |err| {
            self.failSearch(err);
            self.publish(.{ .tree = err });
            return;
        };
        defer model.deinit();
        var watcher: ?native.Watcher = native.Watcher.init(model.root, self.io, self.allocator) catch
            null;
        defer if (watcher) |*watch| watch.deinit();
        if (watcher) |*watch| watch.arm() catch {
            watch.deinit();
            watcher = null;
        };
        self.publish(.{
            .tree = model.scan(.{ .cancel = &self.canceled }),
            .watch_failed = watcher == null,
        });
        var selected: ?Request = null;
        defer if (selected) |item| self.allocator.free(item.path);
        while (!self.canceled.load(.acquire)) {
            const handles = [2]Handle{
                self.request_event,
                if (watcher) |*watch| watch.event() else self.request_event,
            };
            const which = events.wait(handles[0..if (watcher != null) 2 else 1], 0xffffffff) orelse {
                self.failSearch(error.ReadFailed);
                self.publish(.{ .watch_failed = true });
                return;
            };
            if (self.canceled.load(.acquire)) break;
            var update: Update = .{};
            const watch_ready = which == 1 or (watcher != null and events.wait(&.{watcher.?.event()}, 0) != null);
            if (watch_ready) {
                const watch = &watcher.?;
                rearm(watch) catch {
                    watch.deinit();
                    watcher = null;
                    update.watch_failed = true;
                };
                update.tree = model.scan(.{ .cancel = &self.canceled });
            }
            var refresh_preview = watch_ready;
            if (self.takeRequest()) |request| {
                if (selected) |old| self.allocator.free(old.path);
                selected = request;
                refresh_preview = true;
            }
            if (refresh_preview and selected != null) {
                const item = selected.?;
                update.generation = item.generation;
                if (imagePath(item.path)) {
                    update.preview = if (model.readBinaryPreview(item.path, max_image_bytes)) |bytes|
                        .{ .binary = bytes }
                    else |err|
                        .{ .failure = err };
                    update.git_generation = item.generation;
                    update.git = error.Unsupported;
                } else if (model.readPreview(item.path, 256 * 1024)) |bytes| {
                    update.preview = .{ .bytes = bytes };
                    update.git_generation = item.generation;
                    update.git = git.marks(self.allocator, self.io, self.path, item.path, bytes);
                } else |err| {
                    update.preview = .{ .failure = err };
                    update.git_generation = item.generation;
                    update.git = error.Unsupported;
                }
            }
            if (update.tree != null or update.preview != null or update.git != null or update.watch_failed) self.publish(update);
            // Git is deliberately published separately so stale selections can be rejected by the host.
            if (self.takeSearchRequest()) |request| {
                self.publishSearch(
                    text_search.findWithOptions(&model, request.query[0..request.len], &self.search_canceled, request.options),
                    request.generation,
                );
            }
        }
    }

    fn rearm(watch: *native.Watcher) error{WatchFailed}!void {
        try watch.complete();
        try watch.arm();
    }
};

test "workspace worker refreshes the tree and selected preview on nested changes" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/note.txt", .data = "before" });
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(io, &path);
    const ready = try events.create(true);
    defer events.close(ready);
    const Wake = struct {
        fn wake(ptr: *anyopaque) void {
            _ = events.signal(ptr);
        }

        fn take(worker: *Worker, signal: Handle) !Update {
            if (events.wait(&.{signal}, 5000) == null) return error.WorkspaceUpdateTimedOut;
            return worker.take();
        }
    };
    var worker: Worker = undefined;
    try worker.start(t.allocator, io, path[0..path_len], .{ .ptr = ready, .wakeFn = Wake.wake });
    defer worker.deinit();
    {
        var initial = try Wake.take(&worker, ready);
        defer initial.deinit(t.allocator);
        try t.expect(!initial.watch_failed);
        const tree = try initial.tree.?;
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
        if (update.tree) |result| {
            const tree = try result;
            for (tree.items()) |entry| {
                if (refreshed_preview and std.mem.eql(u8, entry.id, "src/added.txt")) return;
            }
        }
    }
    return error.WorkspaceNotRefreshed;
}

test "workspace search supersedes or cancels without changing the preview generation" {
    const t = std.testing;
    const ready = try events.create(true);
    defer events.close(ready);
    const Wake = struct {
        fn wake(_: *anyopaque) void {}
    };
    // Advance the worker's request/publication boundary directly; no timing assumption.
    var worker: Worker = .{
        .allocator = t.allocator,
        .io = t.io,
        .waker = .{ .ptr = ready, .wakeFn = Wake.wake },
        .path = "",
        .thread = undefined,
        .request_event = ready,
    };
    defer worker.pending.deinit(t.allocator);
    try worker.search("first", 1, .{});
    const first = worker.takeSearchRequest().?;
    try t.expectEqualStrings("first", first.query[0..first.len]);
    var query: [6]u8 = "second".*;
    try worker.search(&query, 2, .{ .context_lines = 4 });
    @memset(&query, 'x');
    try t.expect(worker.search_canceled.load(.acquire));
    var stale: project.SearchResult = .{ .arena = .init(t.allocator) };
    _ = try stale.arena.allocator().dupe(u8, "old result");
    worker.publishSearch(stale, first.generation);
    try t.expect(worker.pending.search == null);

    const newest = worker.takeSearchRequest().?;
    try t.expectEqualStrings("second", newest.query[0..newest.len]);
    try t.expectEqual(@as(usize, 4), newest.options.context_lines);
    try t.expect(!worker.search_canceled.load(.acquire));
    worker.publish(.{ .preview = .{ .failure = error.NotFile }, .generation = 7 });
    var pending: project.SearchResult = .{ .arena = .init(t.allocator) };
    _ = try pending.arena.allocator().dupe(u8, "pending result");
    worker.publishSearch(pending, newest.generation);
    try t.expectEqual(@as(u64, 2), worker.pending.search_generation);
    worker.cancelSearch();
    try t.expect(worker.pending.search == null);
    try t.expectEqual(@as(u64, 7), worker.pending.generation);
    try t.expect(worker.pending.preview != null);

    try worker.search("third", 3, .{});
    worker.cancelSearch();
    try t.expect(worker.takeSearchRequest() == null);
}
