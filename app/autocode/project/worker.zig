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
    logger: base.Logger = .disabled,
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
    tree_epoch: u64 = 0,
    finder_epoch: u64 = 0,
    finder_canceled: std.atomic.Value(bool) = .init(false),
    finder_invalidation: ScanOperation.Discard = .superseded,
    pending: Update = .{},

    const Request = struct { path: []u8, generation: u64 };
    const ScanRequest = @import("worker_scan_request.zig").ScanRequest;
    const ScanJob = @import("worker_scan_request.zig").Job;
    const ScanOperation = project.ScanOperation;

    /// The absolute workspace path is borrowed until shutdown; keep `self` pinned.
    /// The caller retains the scan operation on error and relinquishes it on success.
    pub fn start(
        self: *Worker,
        allocator: Allocator,
        io: std.Io,
        path: []const u8,
        waker: base.Waker,
        options: project.ScanPolicy,
        operation: ScanOperation,
    ) (Allocator.Error || std.Thread.SpawnError || error{WatchFailed})!void {
        var policy = try options.clone(allocator);
        errdefer policy.deinit();
        const ready = try events.create(true);
        errdefer events.close(ready);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .waker = waker,
            .logger = operation.span.logger,
            .path = path,
            .request_event = ready,
            .thread = undefined,
            .scan_request = .{
                .policy = policy,
                .tree = .{ .operation = operation, .generation = 0 },
            },
        };
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    /// Own the settings immediately, independently of the UI config's lifetime.
    pub fn configure(self: *Worker, options: project.ScanPolicy, operation: ScanOperation) !void {
        var policy = try options.clone(self.allocator);
        errdefer policy.deinit();
        var old_job: ?ScanJob = null;
        var old_result: ?project.ScanResult = null;
        var old_finder: FinderInvalidation = undefined;
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.request_failure) |err| return err;
            if (self.scan_request.policy) |*old| old.deinit();
            self.scan_request.policy = policy;
            self.tree_epoch +%= 1;
            old_job = self.scan_request.tree;
            self.scan_request.tree = .{ .operation = operation, .generation = self.tree_epoch };
            old_result = self.pending.tree;
            self.pending.tree = null;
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
            var old: Update = .{ .preview = self.pending.preview, .git = self.pending.git };
            self.pending.preview = null;
            self.pending.git = null;
            old.deinit(self.allocator);
            old_finder = self.invalidateFinder(.superseded);
        }
        old_finder.discard(.superseded);
        if (old_job) |*job| job.operation.discard(.superseded);
        if (old_result) |*result| result.discard(.superseded);
        _ = events.signal(self.request_event);
    }

    /// Index a directory on demand without recursively expanding all its descendants.
    pub fn expand(self: *Worker, path: []const u8, operation: ScanOperation) !void {
        try project.validateRelative(path);
        const owned = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(owned);
        var old_job: ?ScanJob = null;
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.request_failure) |err| return err;
            const entry = try self.scan_request.paths.getOrPut(self.allocator, owned);
            if (entry.found_existing) self.allocator.free(owned);
            old_job = self.scan_request.tree;
            self.scan_request.tree = .{ .operation = operation, .generation = self.tree_epoch };
        }
        // All queued paths ride the newest tree job.
        if (old_job) |*job| job.operation.discard(.superseded);
        _ = events.signal(self.request_event);
    }

    /// Request an independent finder snapshot without expanding the regular tree.
    pub fn expandAll(self: *Worker, operation: ScanOperation) project.Error!void {
        var previous: FinderInvalidation = undefined;
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.request_failure) |err| return err;
            previous = self.invalidateFinder(.superseded);
            self.scan_request.finder = .{ .operation = operation, .generation = self.finder_epoch };
        }
        previous.discard(.superseded);
        _ = events.signal(self.request_event);
    }

    const FinderInvalidation = struct {
        job: ?ScanJob,
        result: ?project.ScanResult,

        fn discard(self: *FinderInvalidation, reason: ScanOperation.Discard) void {
            if (self.job) |*job| job.operation.discard(reason);
            if (self.result) |*result| result.discard(reason);
        }
    };

    // Under the worker mutex. The callback to the log sink is outside the mutex.
    fn invalidateFinder(self: *Worker, reason: ScanOperation.Discard) FinderInvalidation {
        self.finder_epoch +%= 1;
        if (!self.finder_canceled.swap(true, .acq_rel)) self.finder_invalidation = reason;
        const previous: FinderInvalidation = .{
            .job = ScanJob.take(&self.scan_request.finder),
            .result = self.pending.finder,
        };
        self.pending.finder = null;
        return previous;
    }

    pub fn cancelFinder(self: *Worker, reason: ScanOperation.Discard) void {
        self.mutex.lockUncancelable(self.io);
        var previous = self.invalidateFinder(reason);
        self.mutex.unlock(self.io);
        previous.discard(reason);
    }

    fn publishFinder(self: *Worker, result: project.ScanResult) void {
        const discard: ?ScanOperation.Discard = blk: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.canceled.load(.acquire)) break :blk .canceled;
            if (self.finder_epoch != result.generation) break :blk self.finder_invalidation;
            std.debug.assert(self.pending.finder == null);
            self.pending.finder = result;
            break :blk null;
        };
        if (discard) |reason| {
            var stale = result;
            stale.discard(reason);
        } else self.waker.wake();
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
        self.cancelFinder(.canceled);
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
        var old: Update = .{};
        const discard: ScanOperation.Discard = blk: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            const canceled = self.canceled.load(.acquire);
            if (update.branch) |branch| self.pending.branch = branch;
            if (update.tree) |tree| {
                if (!canceled and tree.generation == self.tree_epoch) {
                    old.tree = self.pending.tree;
                    self.pending.tree = tree;
                } else old.tree = tree;
            }
            if (self.scan_request.policy != null) {
                old.preview = update.preview;
                old.git = update.git;
            } else {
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
            break :blk if (canceled) .canceled else .superseded;
        };
        if (old.tree) |*tree| tree.discard(discard);
        old.tree = null;
        old.deinit(self.allocator);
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
        var request = self.scan_request;
        request.tree_generation = self.tree_epoch;
        self.scan_request = .{};
        if (request.finder != null) self.finder_canceled.store(false, .release);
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

    // Called after a terminal model or wait failure; no future scan requests can queue.
    fn failRequests(self: *Worker, err: project.Error) ScanRequest {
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
        self.search_state.failQueued(&self.pending, err);
        const requests = self.scan_request;
        self.scan_request = .{};
        return requests;
    }

    fn failScans(self: *Worker, request: *ScanRequest, err: project.Error, phase: ScanOperation.Phase) void {
        if (ScanJob.take(&request.tree)) |job| self.publish(.{ .tree = job.result(err, phase) });
        if (ScanJob.take(&request.finder)) |job| self.publishFinder(job.result(err, phase));
    }

    fn run(self: *Worker) void {
        var model: project.Model = undefined;
        var watcher: ?native.Watcher = null;
        {
            var initial = self.takeScanRequest();
            defer initial.deinit(self.allocator);
            if (self.canceled.load(.acquire)) return;
            const job = ScanJob.take(&initial.tree).?;
            const initialized = initModel(self, job, &watcher);
            model = initialized catch |err| {
                var queued = self.failRequests(err);
                defer queued.deinit(self.allocator);
                self.publish(.{ .tree = job.result(err, .model) });
                self.failScans(&initial, err, .model);
                self.failScans(&queued, err, .model);
                return;
            };
            const applied = applyScanRequest(&initial, &model, job);
            self.publish(.{
                .tree = self.scan(job, &model, applied, false),
                .watch_failed = watcher == null,
                .branch = if (model.scanPolicy().git_enabled) git.branch(self.allocator, self.io, model.root) else .{},
            });
            if (ScanJob.take(&initial.finder)) |finder| self.publishFinder(self.scan(finder, &model, applied, true));
        }
        defer model.deinit();
        defer if (watcher) |*watch| watch.deinit();
        var selected: ?Request = null;
        defer if (selected) |item| self.allocator.free(item.path);
        while (!self.canceled.load(.acquire)) {
            const handles = [2]Handle{
                self.request_event,
                if (watcher) |*watch| watch.event() else self.request_event,
            };
            const which = events.wait(handles[0..if (watcher != null) 2 else 1], 0xffffffff) orelse {
                var queued = self.failRequests(error.ReadFailed);
                defer queued.deinit(self.allocator);
                self.failScans(&queued, error.ReadFailed, .wait);
                self.publish(.{ .watch_failed = true });
                return;
            };
            if (self.canceled.load(.acquire)) break;
            var update: Update = .{};
            const watch_ready = which == 1 or (watcher != null and events.wait(&.{watcher.?.event()}, 0) != null);
            var scan_request = self.takeScanRequest();
            defer scan_request.deinit(self.allocator);
            const configured = scan_request.policy != null;
            var tree = ScanJob.take(&scan_request.tree);
            if (watch_ready) {
                if (tree == null) tree = .{
                    .operation = .start(self.logger, &self.io, .watch),
                    .generation = scan_request.tree_generation,
                };
                const watch = &watcher.?;
                const guard = tree.?.operation.span.trace.associatePanic();
                defer guard.restore();
                rearm(watch) catch {
                    watch.deinit();
                    watcher = null;
                    update.watch_failed = true;
                    tree.?.operation.warn(.watch, .unavailable);
                };
            }
            const applied: project.Error!void = if (tree) |job| applyScanRequest(&scan_request, &model, job) else {};
            if (tree) |job| update.tree = self.scan(job, &model, applied, false);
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
            if (ScanJob.take(&scan_request.finder)) |finder| self.publishFinder(self.scan(finder, &model, applied, true));
            self.refreshSearch(&model);
            if (policy.git_enabled and policy.git_status) self.refreshGitPanel(&model, watch_ready);
            self.history.refresh(self, &model, if (selected) |item| item.path else null, refresh_preview);
            self.commit_files.refresh(self, &model);
        }
    }

    fn initModel(self: *Worker, job: ScanJob, watcher: *?native.Watcher) project.Error!project.Model {
        const guard = job.operation.span.trace.associatePanic();
        defer guard.restore();
        const model = try project.Model.init(self.allocator, self.io, self.path, .{});
        watcher.* = native.Watcher.init(model.root, self.io, self.allocator) catch null;
        if (watcher.*) |*watch| watch.arm() catch {
            watch.deinit();
            watcher.* = null;
        };
        if (watcher.* == null) job.operation.warn(.watch, .unavailable);
        return model;
    }

    fn applyScanRequest(request: *ScanRequest, model: *project.Model, job: ScanJob) project.Error!void {
        const guard = job.operation.span.trace.associatePanic();
        defer guard.restore();
        try request.apply(model);
    }

    fn scan(self: *Worker, job: ScanJob, model: *project.Model, applied: project.Error!void, finder: bool) project.ScanResult {
        const guard = job.operation.span.trace.associatePanic();
        defer guard.restore();
        applied catch |err| return job.result(err, .apply);
        return job.result(model.scan(if (finder) .{
            .complete = true,
            .max_visited_entries = 40_000,
            .max_path_bytes = 8 * 1024 * 1024,
            .cancel = &self.finder_canceled,
        } else .{ .cancel = &self.canceled }), .scan);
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
    const ScanOperation = Worker.ScanOperation;
    const ScanJob = Worker.ScanJob;
    const io = t.io;
    var logs = base.MemorySink.init(t.allocator, io);
    defer logs.deinit();
    const logger = base.Logger.init(logs.sink(), base.log.ioClock(&io), .info);
    const ready = try events.create(true);
    defer events.close(ready);
    const Wake = struct {
        fn wake(_: *anyopaque) void {}
    };
    var worker: Worker = .{
        .allocator = t.allocator,
        .io = t.io,
        .waker = .{ .ptr = ready, .wakeFn = Wake.wake },
        .path = "private-root",
        .thread = undefined,
        .request_event = ready,
    };
    defer worker.pending.deinit(t.allocator);
    defer worker.scan_request.deinit(t.allocator);
    const canceled = ScanOperation.start(logger, &io, .finder);
    try worker.expandAll(canceled);
    var stale = worker.takeScanRequest();
    defer stale.deinit(t.allocator);

    const configure = ScanOperation.start(logger, &io, .configure);
    var pattern = "**/private-pattern.tmp".*;
    try worker.configure(.{ .exclusions = &.{&pattern}, .depth = 2 }, configure);
    @memset(&pattern, 'x');
    const expand = ScanOperation.start(logger, &io, .expand);
    var path = "private-dir".*;
    try worker.expand(&path, expand);
    @memset(&path, 'x');
    const superseded = ScanJob.take(&stale.finder).?;
    worker.publishFinder(superseded.result(.{ .allocator = t.allocator, .entries = &.{} }, .scan));
    try t.expect(worker.pending.finder == null);

    const failed = ScanOperation.start(logger, &io, .finder);
    try worker.expandAll(failed);
    var current = worker.takeScanRequest();
    defer current.deinit(t.allocator);
    try t.expectEqualStrings("**/private-pattern.tmp", current.policy.?.value.exclusions[0]);
    try t.expect(current.paths.contains("private-dir"));
    const finder = ScanJob.take(&current.finder).?;
    worker.publishFinder(finder.result(error.EntryLimitExceeded, .scan));
    try t.expectError(error.EntryLimitExceeded, worker.pending.finder.?.value);
    worker.cancelFinder(.canceled); // Failure stays failed even when later discarded.

    const tree = ScanJob.take(&current.tree).?;
    worker.publish(.{ .tree = tree.result(.{ .allocator = t.allocator, .entries = &.{} }, .scan) });
    var update = worker.take();
    defer update.deinit(t.allocator);
    var snapshot = try update.tree.?.accept();
    update.tree = null;
    defer snapshot.deinit();

    const closed = ScanOperation.start(logger, &io, .finder);
    try worker.expandAll(closed);
    worker.cancelFinder(.canceled);

    const expected = [_]struct {
        trace: base.TraceId,
        outcome: []const u8,
        reason: []const u8 = "",
        warnings: usize = 0,
    }{
        .{ .trace = canceled.span.trace, .outcome = "canceled", .reason = "superseded" },
        .{ .trace = configure.span.trace, .outcome = "canceled", .reason = "superseded" },
        .{ .trace = expand.span.trace, .outcome = "ok" },
        .{ .trace = failed.span.trace, .outcome = "failed", .warnings = 1 },
        .{ .trace = closed.span.trace, .outcome = "canceled", .reason = "canceled" },
    };
    for (expected, 0..) |item, i| {
        try t.expect(item.trace != .none);
        for (expected[0..i]) |previous| try t.expect(item.trace != previous.trace);
        var trace_buf: [32]u8 = undefined;
        const trace = try std.fmt.bufPrint(&trace_buf, "\"trace\":\"{x:0>16}\"", .{@backingInt(item.trace)});
        var outcome_buf: [32]u8 = undefined;
        const outcome = try std.fmt.bufPrint(&outcome_buf, "\"outcome\":\"{s}\"", .{item.outcome});
        var terminal: usize = 0;
        var warnings: usize = 0;
        for (logs.lines.items) |line| {
            try t.expect(std.mem.indexOf(u8, line, "private-") == null);
            if (std.mem.indexOf(u8, line, trace) == null) continue;
            if (std.mem.indexOf(u8, line, "\"event\":\"app.workspace.scan_failed\"") != null) warnings += 1;
            if (std.mem.indexOf(u8, line, "\"event\":\"app.workspace.scan_finished\"") == null) continue;
            try t.expect(std.mem.indexOf(u8, line, outcome) != null);
            try t.expect(std.mem.indexOf(u8, line, "\"elapsed_ms\":") != null);
            if (std.mem.eql(u8, item.outcome, "ok")) try t.expect(std.mem.indexOf(u8, line, "\"level\":\"info\"") != null);
            if (item.reason.len != 0) {
                var reason_buf: [32]u8 = undefined;
                const reason = try std.fmt.bufPrint(&reason_buf, "\"reason\":\"{s}\"", .{item.reason});
                try t.expect(std.mem.indexOf(u8, line, reason) != null);
            }
            terminal += 1;
        }
        try t.expectEqual(@as(usize, 1), terminal);
        try t.expectEqual(item.warnings, warnings);
    }
    try t.expectEqual(2 * expected.len + 1, logs.lines.items.len); // Starts, terminals, and one failure diagnostic.
}
