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

const results = @import("worker_update.zig");
pub const Preview = results.Preview;
pub const Update = results.Update;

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
    latest_search: ?SearchRequest = null,
    search_failure: ?project.Error = null,
    scan_request: ScanRequest = .{},
    finder_epoch: u64 = 0,
    finder_requested: bool = false,
    pending: Update = .{},

    const Request = struct { path: []u8, generation: u64 };
    const SearchRequest = struct {
        query: [project.max_search_query]u8 = undefined,
        len: usize,
        generation: u64,
        options: text_search.SearchOptions,
    };

    const ScanRequest = struct {
        policy: ?project.ScanPolicy.Owned = null,
        paths: std.StringHashMapUnmanaged(void) = .empty,
        finder: ?u64 = null,

        fn deinit(self: *ScanRequest, allocator: Allocator) void {
            if (self.policy) |*policy| policy.deinit();
            var keys = self.paths.keyIterator();
            while (keys.next()) |key| allocator.free(key.*);
            self.paths.deinit(allocator);
        }

        fn apply(self: *ScanRequest, model: *project.Model) Allocator.Error!bool {
            const changed = self.policy != null or self.paths.count() != 0;
            if (self.policy) |policy| model.adoptPolicy(policy);
            self.policy = null;
            try model.adoptExpansions(&self.paths);
            return changed;
        }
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

    /// Own the settings immediately, independently of the UI config's lifetime.
    pub fn configure(self: *Worker, options: project.ScanPolicy) !void {
        var policy = try options.clone(self.allocator);
        errdefer policy.deinit();
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.search_failure) |err| return err;
            if (self.scan_request.policy) |*old| old.deinit();
            self.scan_request.policy = policy;
            self.search_canceled.store(true, .release);
            self.pending.clearSearch();
            self.search_request = self.latest_search;
            Update.clearSnapshot(self.pending.tree);
            self.pending.tree = null;
            var old: Update = .{ .preview = self.pending.preview, .git = self.pending.git };
            self.pending.preview = null;
            self.pending.git = null;
            old.deinit(self.allocator);
            const refresh_finder = self.finder_requested;
            self.invalidateFinder();
            if (refresh_finder) self.scan_request.finder = self.finder_epoch;
        }
        _ = events.signal(self.request_event);
    }

    /// Index a directory on demand without recursively expanding all its descendants.
    pub fn expand(self: *Worker, path: []const u8) !void {
        try project.validateRelative(path);
        const owned = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(owned);
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.search_failure) |err| return err;
            const entry = try self.scan_request.paths.getOrPut(self.allocator, owned);
            if (entry.found_existing) self.allocator.free(owned);
        }
        _ = events.signal(self.request_event);
    }

    /// Request an independent finder snapshot without expanding the regular tree.
    pub fn expandAll(self: *Worker) void {
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.invalidateFinder();
            if (self.search_failure) |err| {
                self.pending.finder = err;
            } else {
                self.finder_requested = true;
                self.scan_request.finder = self.finder_epoch;
            }
        }
        self.waker.wake();
        _ = events.signal(self.request_event);
    }

    fn invalidateFinder(self: *Worker) void {
        self.finder_epoch +%= 1;
        Update.clearSnapshot(self.pending.finder);
        self.pending.finder = null;
    }

    fn publishFinder(self: *Worker, epoch: u64, result: project.Error!project.Snapshot) void {
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.finder_epoch != epoch or self.canceled.load(.acquire)) {
                Update.clearSnapshot(result);
                return;
            }
            self.finder_requested = false;
            Update.clearSnapshot(self.pending.finder);
            self.pending.finder = result;
        }
        self.waker.wake();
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
            self.latest_search = self.search_request;
        }
        _ = events.signal(self.request_event);
    }

    /// Drops queued and unpublished results and cooperatively stops an active search.
    pub fn cancelSearch(self: *Worker) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.search_canceled.store(true, .release);
        self.search_request = null;
        self.latest_search = null;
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
        self.scan_request.deinit(self.allocator);
        self.pending.deinit(self.allocator);
        self.* = undefined;
    }

    fn publish(self: *Worker, update: Update) void {
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            var old: Update = .{};
            if (update.branch) |branch| self.pending.branch = branch;
            if (self.scan_request.policy != null) {
                old = update;
            } else {
                if (update.tree) |tree| {
                    old.tree = self.pending.tree;
                    self.pending.tree = tree;
                }
                if (update.preview) |p| {
                    old.preview = self.pending.preview;
                    self.pending.preview = p;
                    self.pending.generation = update.generation;
                    self.pending.preview_linked = update.preview_linked;
                }
                if (update.git) |marks| {
                    old.git = self.pending.git;
                    self.pending.git = marks;
                    self.pending.git_generation = update.git_generation;
                }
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

    fn takeScanRequest(self: *Worker) ScanRequest {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const request = self.scan_request;
        self.scan_request = .{};
        return request;
    }

    fn takeSearchRequest(self: *Worker) ?SearchRequest {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.canceled.load(.acquire)) return null;
        if (self.scan_request.policy != null) return null;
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
        if (self.finder_requested) {
            Update.clearSnapshot(self.pending.finder);
            self.pending.finder = err;
            self.finder_requested = false;
            self.scan_request.finder = null;
        }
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
        {
            var request = self.takeScanRequest();
            defer request.deinit(self.allocator);
            const applied = request.apply(&model);
            self.publish(.{
                .tree = if (applied) |_| model.scan(.{ .cancel = &self.canceled }) else |err| err,
                .watch_failed = watcher == null,
                .branch = git.branch(self.allocator, self.io, model.root),
            });
            if (request.finder) |epoch| self.publishFinder(epoch, if (applied) |_| self.scanFinder(&model) else |err| err);
        }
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
                update.branch = git.branch(self.allocator, self.io, model.root);
                const watch = &watcher.?;
                rearm(watch) catch {
                    watch.deinit();
                    watcher = null;
                    update.watch_failed = true;
                };
            }
            var scan_request = self.takeScanRequest();
            defer scan_request.deinit(self.allocator);
            const configured = scan_request.policy != null;
            if (scan_request.apply(&model)) |rescan| {
                if (rescan or watch_ready) update.tree = model.scan(.{ .cancel = &self.canceled });
            } else |err| update.tree = err;
            var refresh_preview = watch_ready or configured;
            if (self.takeRequest()) |request| {
                if (selected) |old| self.allocator.free(old.path);
                selected = request;
                refresh_preview = true;
            }
            if (refresh_preview and selected != null) {
                const item = selected.?;
                update.generation = item.generation;
                const image = imagePath(item.path);
                update.git_generation = item.generation;
                update.git = error.Unsupported;
                if (model.readCheckedPreview(item.path, if (image) max_image_bytes else 256 * 1024, !image)) |preview| {
                    update.preview = if (image) .{ .binary = preview.bytes } else .{ .bytes = preview.bytes };
                    update.preview_linked = preview.linked;
                    if (!image and !preview.linked) update.git = git.marks(self.allocator, self.io, self.path, item.path, preview.bytes);
                } else |err| update.preview = .{ .failure = err };
            }
            if (update.tree != null or update.preview != null or update.git != null or update.branch != null or update.watch_failed) self.publish(update);
            if (scan_request.finder) |epoch| self.publishFinder(epoch, self.scanFinder(&model));
            if (self.takeSearchRequest()) |request| {
                self.publishSearch(
                    text_search.findWithOptions(&model, request.query[0..request.len], &self.search_canceled, request.options),
                    request.generation,
                );
            }
        }
    }

    fn scanFinder(self: *Worker, model: *project.Model) project.Error!project.Snapshot {
        return model.scan(.{
            .complete = true,
            .max_visited_entries = 40_000,
            .max_path_bytes = 8 * 1024 * 1024,
            .cancel = &self.canceled,
        });
    }

    fn rearm(watch: *native.Watcher) error{WatchFailed}!void {
        try watch.complete();
        try watch.arm();
    }
};

test {
    _ = @import("worker_watch_test.zig");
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

test "workspace scan requests own inputs and discard superseded finder results" {
    const t = std.testing;
    const ready = try events.create(true);
    defer events.close(ready);
    const Wake = struct {
        fn wake(_: *anyopaque) void {}
    };
    var worker: Worker = .{
        .allocator = t.allocator,
        .io = t.io,
        .waker = .{ .ptr = ready, .wakeFn = Wake.wake },
        .path = "",
        .thread = undefined,
        .request_event = ready,
    };
    defer worker.pending.deinit(t.allocator);
    defer worker.scan_request.deinit(t.allocator);
    worker.expandAll();
    var superseded = worker.takeScanRequest();
    defer superseded.deinit(t.allocator);
    var pattern = "**/*.tmp".*;
    try worker.configure(.{ .exclusions = &.{&pattern}, .depth = 2 });
    @memset(&pattern, 'x');
    var path = "docs".*;
    try worker.expand(&path);
    @memset(&path, 'x');
    worker.publishFinder(superseded.finder.?, error.ReadFailed);
    try t.expect(worker.pending.finder == null);
    var current = worker.takeScanRequest();
    defer current.deinit(t.allocator);
    try t.expectEqualStrings("**/*.tmp", current.policy.?.value.exclusions[0]);
    try t.expect(current.paths.contains("docs"));
    worker.publishFinder(current.finder.?, error.EntryLimitExceeded);
    try t.expectError(error.EntryLimitExceeded, worker.pending.finder.?);
}
