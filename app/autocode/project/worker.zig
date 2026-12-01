//! One Windows worker owns scanning, preview reads, text search and the directory watcher.
const std = @import("std");
const base = @import("zigui_base");
const project = @import("root.zig");
const text_search = @import("search.zig");
const SearchState = @import("worker_search.zig").SearchState;
const git = @import("git.zig");
const git_panel = @import("git_panel.zig");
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
    git_panel_canceled: std.atomic.Value(bool) = .init(false),
    git_panel_enabled: ?u64 = null,
    git_panel_requested: bool = false,
    history: @import("worker_git_history.zig").State = .{},
    commit_files: @import("worker_commit_files.zig").State = .{},
    // Protects request slots and coalesced results; no I/O under this lock.
    mutex: std.Io.Mutex = .init,
    request: ?Request = null,
    search_state: SearchState = .{},
    request_failure: ?project.Error = null,
    scan_request: ScanRequest = .{},
    finder_epoch: u64 = 0,
    finder_requested: bool = false,
    pending: Update = .{},

    const Request = struct { path: []u8, generation: u64 };
    const ScanRequest = @import("worker_scan_request.zig").ScanRequest;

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
            if (self.request_failure) |err| return err;
            if (self.scan_request.policy) |*old| old.deinit();
            self.scan_request.policy = policy;
            self.history.canceled.store(true, .release);
            self.pending.clearHistory();
            // The UI resets expansions with every reconfiguration and asks again.
            self.commit_files.canceled.store(true, .release);
            self.commit_files.queued = null;
            self.pending.clearCommitFiles();
            self.git_panel_canceled.store(true, .release);
            self.search_state.refresh(&self.pending);
            self.pending.clearGitPanel();
            self.git_panel_requested = self.git_panel_enabled != null;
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
            if (self.request_failure) |err| return err;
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
            if (self.request_failure) |err| {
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
            if (self.request_failure) |err| return err;
            self.search_state.queue(&self.pending, query, generation, options);
        }
        _ = events.signal(self.request_event);
    }

    /// Drops queued and unpublished results and cooperatively stops an active search.
    pub fn cancelSearch(self: *Worker) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.search_state.cancel(&self.pending);
    }

    /// Also subscribes this generation to watcher and workspace-policy refreshes.
    pub fn requestGitPanel(self: *Worker, generation: u64) void {
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.git_panel_canceled.store(true, .release);
            self.pending.clearGitPanel();
            if (self.request_failure != null) {
                self.pending.git_panel = .unavailable;
                self.pending.git_panel_generation = generation;
            } else {
                self.git_panel_enabled = generation;
                self.git_panel_requested = true;
            }
        }
        self.waker.wake();
        _ = events.signal(self.request_event);
    }

    pub fn cancelGitPanel(self: *Worker) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.git_panel_canceled.store(true, .release);
        self.git_panel_enabled = null;
        self.git_panel_requested = false;
        self.pending.clearGitPanel();
    }

    fn takeGitPanel(self: *Worker, watched: bool) ?u64 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.canceled.load(.acquire) or self.scan_request.policy != null) return null;
        const generation = self.git_panel_enabled orelse return null;
        if (!watched and !self.git_panel_requested) return null;
        self.git_panel_requested = false;
        self.git_panel_canceled.store(false, .release);
        return generation;
    }

    fn refreshGitPanel(self: *Worker, model: *project.Model, watched: bool) void {
        const generation = self.takeGitPanel(watched) orelse return;
        var result = git_panel.scan(model, &self.git_panel_canceled) catch return;
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.canceled.load(.acquire) or self.git_panel_canceled.load(.acquire)) {
                result.deinit();
                return;
            }
            self.pending.clearGitPanel();
            self.pending.git_panel = result;
            self.pending.git_panel_generation = generation;
        }
        self.waker.wake();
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
        self.cancelGitPanel();
        self.history.canceled.store(true, .release);
        self.commit_files.canceled.store(true, .release);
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

    fn refreshSearch(self: *Worker, model: *project.Model) void {
        const request = queued: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.canceled.load(.acquire) or self.scan_request.policy != null) return;
            break :queued self.search_state.take() orelse return;
        };
        const result = text_search.findWithOptions(model, request.query[0..request.len], &self.search_state.canceled, request.options);
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (!self.search_state.publish(&self.pending, result, request.generation, self.canceled.load(.acquire))) return;
        }
        self.waker.wake();
    }

    // Called before publishing a terminal model or wait failure, which already wakes the UI.
    fn failRequests(self: *Worker, err: project.Error) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.request_failure = err;
        self.history.fail(self);
        self.commit_files.fail(self);
        if (self.git_panel_enabled) |generation| {
            self.pending.clearGitPanel();
            self.pending.git_panel = .unavailable;
            self.pending.git_panel_generation = generation;
            self.git_panel_enabled = null;
            self.git_panel_requested = false;
        }
        if (self.finder_requested) {
            Update.clearSnapshot(self.pending.finder);
            self.pending.finder = err;
            self.finder_requested = false;
            self.scan_request.finder = null;
        }
        self.search_state.failQueued(&self.pending, err);
    }

    fn run(self: *Worker) void {
        var model = project.Model.init(self.allocator, self.io, self.path, .{}) catch |err| {
            self.failRequests(err);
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
                .branch = if (model.scanPolicy().git_enabled) git.branch(self.allocator, self.io, model.root) else .{},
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
                self.failRequests(error.ReadFailed);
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
            }
            var scan_request = self.takeScanRequest();
            defer scan_request.deinit(self.allocator);
            const configured = scan_request.policy != null;
            if (scan_request.apply(&model)) |rescan| {
                if (rescan or watch_ready) update.tree = model.scan(.{ .cancel = &self.canceled });
            } else |err| update.tree = err;
            const policy = model.scanPolicy();
            if (watch_ready or configured) update.branch = if (policy.git_enabled) git.branch(self.allocator, self.io, model.root) else .{};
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
                    if (policy.git_enabled and !image and !preview.linked) {
                        const decorations = if (policy.git_diff) @import("git_markers.zig").read(&model, item.path, preview.bytes, &self.canceled) else error.Unsupported;
                        update.git = decorations catch |err| switch (err) {
                            error.OutOfMemory => error.OutOfMemory,
                            else => if (policy.git_status and !policy.git_diff) git.marks(self.allocator, self.io, self.path, item.path, preview.bytes) else error.Unsupported,
                        };
                    }
                } else |err| update.preview = .{ .failure = err };
            }
            if (update.tree != null or update.preview != null or update.git != null or update.branch != null or update.watch_failed) self.publish(update);
            if (scan_request.finder) |epoch| self.publishFinder(epoch, self.scanFinder(&model));
            self.refreshSearch(&model);
            if (policy.git_enabled and policy.git_status) self.refreshGitPanel(&model, watch_ready);
            self.history.refresh(self, &model, if (selected) |item| item.path else null, refresh_preview);
            self.commit_files.refresh(self, &model);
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
    _ = @import("worker_search.zig");
    _ = @import("git_markers.zig");
}

test "workspace worker scan requests own inputs and discard superseded finder results" {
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
