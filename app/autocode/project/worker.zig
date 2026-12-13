//! One Windows worker owns scanning, preview reads, text search and the directory watcher.
const std = @import("std");
const base = @import("zigui_base");
const project = @import("root.zig");
const text_search = @import("search.zig");
const SearchState = @import("worker_search.zig").SearchState;
const previews = @import("worker_preview.zig");
const scan = @import("worker_scan.zig");
const publication = @import("worker_publication.zig");
const git_panel = @import("git_panel.zig");
const native = @import("platform/windows/watcher.zig");
const events = native.events;
const Allocator = std.mem.Allocator;
const Handle = std.os.windows.HANDLE;

const results = @import("worker_update.zig");
pub const Preview = results.Preview;
pub const Update = results.Update;

/// The pinned worker owns all request slots, result handoff and thread coordination.
pub const Worker = struct {
    allocator: Allocator,
    io: std.Io,
    waker: base.Waker,
    logger: base.Logger = .disabled,
    path: []const u8,
    thread: std.Thread,
    request_event: Handle,
    startup: std.atomic.Value(Startup) = .init(.released),
    canceled: std.atomic.Value(bool) = .init(false),
    panel: @import("worker_git_panel.zig").State = .{},
    history: @import("worker_git_history.zig").State = .{},
    commit_files: @import("worker_commit_files.zig").State = .{},
    // Protects request slots and coalesced results; no I/O under this lock.
    mutex: std.Io.Mutex = .init,
    request: ?Request = null,
    search_state: SearchState = .{},
    request_failure: ?project.Error = null,
    scan_request: ScanRequest = .{},
    tree_epoch: u64 = 0,
    finder: @import("worker_finder.zig").State = .{},
    pending: Update = .{},

    const Request = previews.Request;
    const Selection = publication.Selection;
    const Startup = scan.Startup;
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
        restore: bool,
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
            .startup = .init(if (restore) .collecting else .released),
            .scan_request = .{
                .policy = policy,
                .tree = .{ .operation = operation, .generation = 0 },
            },
        };
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    /// Ends startup selection collection exactly once. `preview` means the UI
    /// will acknowledge the first document frame before the initial scan runs.
    pub fn finishStartupSelection(self: *Worker, preview: bool) bool {
        const next: Startup = if (preview) .preview else .released;
        if (self.startup.cmpxchgStrong(.collecting, next, .acq_rel, .acquire) != null) return false;
        _ = events.signal(self.request_event);
        return preview;
    }

    /// Resume the initial scan after presentation or a policy change.
    pub fn releaseStartupScan(self: *Worker) void {
        self.startup.store(.released, .release);
        _ = events.signal(self.request_event);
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
            // A pending policy can invalidate the preview the UI would acknowledge.
            if (self.startup.load(.acquire) == .preview) self.releaseStartupScan();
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
            self.panel.reconfigure(&self.pending);
            self.search_state.refresh(&self.pending);
            var old: Update = .{ .preview = self.pending.preview, .git = self.pending.git };
            self.pending.preview = null;
            self.pending.git = null;
            old.deinit(self.allocator);
            old_finder = self.finder.invalidate(&self.scan_request, &self.pending, .superseded);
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
            previous = self.finder.invalidate(&self.scan_request, &self.pending, .superseded);
            self.scan_request.finder = .{ .operation = operation, .generation = self.finder.epoch };
        }
        previous.discard(.superseded);
        _ = events.signal(self.request_event);
    }

    const FinderInvalidation = @import("worker_finder.zig").Invalidation;

    /// Invalidate queued and active finder scans without canceling the tree.
    pub fn cancelFinder(self: *Worker, reason: ScanOperation.Discard) void {
        self.mutex.lockUncancelable(self.io);
        var previous = self.finder.invalidate(&self.scan_request, &self.pending, reason);
        self.mutex.unlock(self.io);
        previous.discard(reason);
    }

    /// Publish a completed finder scan or discard it on the worker thread.
    pub fn publishFinder(self: *Worker, result: project.ScanResult) void {
        const discard: ?ScanOperation.Discard = blk: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            const stopped = self.canceled.load(.acquire);
            break :blk self.finder.publish(&self.pending, result, stopped);
        };
        if (discard) |reason| {
            var stale = result;
            stale.discard(reason);
        } else self.waker.wake();
    }

    /// Copies the latest selection. Work already in flight carries its original generation.
    pub fn select(self: *Worker, path: []const u8, generation: u64) project.Error!void {
        const owned = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(owned);
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.request_failure) |err| return err;
            if (self.request) |old| self.allocator.free(old.path);
            self.request = .{ .path = owned, .generation = generation };
        }
        _ = events.signal(self.request_event);
    }

    /// Queues a copy of the newest query and supersedes older search work, not preview work.
    pub fn search(
        self: *Worker,
        query: []const u8,
        generation: u64,
        options: text_search.SearchOptions,
    ) !void {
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
            self.panel.subscribe(&self.pending, generation);
            if (self.request_failure != null) self.panel.fail(&self.pending);
        }
        self.waker.wake();
        _ = events.signal(self.request_event);
    }

    /// Cancel any active panel scan and remove its subscription.
    pub fn cancelGitPanel(self: *Worker) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.panel.subscribe(&self.pending, null);
    }

    fn refreshGitPanel(self: *Worker, model: *project.Model, watched: bool) void {
        const generation = slot: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.canceled.load(.acquire) or self.scan_request.policy != null) return;
            break :slot self.panel.take(watched) orelse return;
        };
        const result = git_panel.scan(model, &self.panel.canceled) catch return;
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            const stopped = self.canceled.load(.acquire);
            if (!self.panel.publish(&self.pending, result, generation, stopped)) return;
        }
        self.waker.wake();
    }

    /// Transfer all coalesced results to the UI.
    pub fn take(self: *Worker) Update {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const update = self.pending;
        self.pending = .{};
        return update;
    }

    /// Cancel active tasks, join the thread and discard all unclaimed results.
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

    /// Borrow worker-thread publication and preview slots for the duration of a scan.
    pub fn publicationChannel(self: *Worker) publication.Channel {
        return .{
            .allocator = self.allocator,
            .io = self.io,
            .waker = self.waker,
            .mutex = &self.mutex,
            .canceled = &self.canceled,
            .scan_request = &self.scan_request,
            .tree_epoch = &self.tree_epoch,
            .pending = &self.pending,
            .request = &self.request,
        };
    }

    /// Transfer the next queued batch to the worker thread.
    pub fn takeScanRequest(self: *Worker) ScanRequest {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var request = self.scan_request;
        request.tree_generation = self.tree_epoch;
        self.scan_request = .{};
        if (request.finder != null) self.finder.canceled.store(false, .release);
        return request;
    }

    fn refreshSearch(self: *Worker, model: *project.Model) void {
        const request = queued: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.canceled.load(.acquire) or self.scan_request.policy != null) return;
            break :queued self.search_state.take() orelse return;
        };
        const result = text_search.findWithOptions(
            model,
            request.query[0..request.len],
            &self.search_state.canceled,
            request.options,
        );
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            const stopped = self.canceled.load(.acquire);
            const state = &self.search_state;
            if (!state.publish(&self.pending, result, request.generation, stopped)) return;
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
        self.panel.fail(&self.pending);
        self.search_state.failQueued(&self.pending, err);
        const requests = self.scan_request;
        self.scan_request = .{};
        return requests;
    }

    fn failScans(
        self: *Worker,
        request: *ScanRequest,
        err: project.Error,
        phase: ScanOperation.Phase,
    ) void {
        if (ScanJob.take(&request.tree)) |job|
            self.publicationChannel().publish(.{ .tree = job.result(err, phase) });
        if (ScanJob.take(&request.finder)) |job| self.publishFinder(job.result(err, phase));
    }

    fn run(self: *Worker) void {
        const gate = &self.startup;
        const stop = &self.canceled;
        const event = self.request_event;
        if (!scan.waitStartup(self.io, event, gate, stop, .collecting)) return;
        const channel = self.publicationChannel();
        var selected: Selection = .{
            .channel = &channel,
            .state = .{ .root = self.path, .canceled = &self.canceled },
        };
        defer selected.state.deinit(self.allocator);
        var session: scan.Session = .{
            .model = undefined,
            .batch = .{ .context = &selected, .run = Selection.betweenBatches },
            .canceled = &self.canceled,
            .finder_canceled = &self.finder.canceled,
        };
        var initial = self.takeScanRequest();
        defer initial.deinit(self.allocator);
        if (self.canceled.load(.acquire)) return;
        const job = ScanJob.take(&initial.tree).?;
        session.open(self.allocator, self.io, self.path, job) catch |err| {
            var queued = self.failRequests(err);
            defer queued.deinit(self.allocator);
            channel.failPreview(err);
            channel.publish(.{ .tree = job.result(err, .model) });
            self.failScans(&initial, err, .model);
            self.failScans(&queued, err, .model);
            return;
        };
        defer session.deinit();
        const model = &session.model;
        const applied = session.apply(&initial, job);
        const document_first = self.startup.load(.acquire) == .preview;
        if (document_first) {
            if (channel.takeRequest(false)) |item| {
                channel.publish(selected.state.select(model, item, true));
                if (!scan.waitStartup(self.io, event, gate, stop, .preview)) {
                    var stopped = job;
                    stopped.operation.discard(.canceled);
                    return;
                }
            }
            self.startup.store(.released, .release);
        }
        const tree = session.scan(job, applied, .tree);
        selected.service(model, true);
        const watch_failed = session.watcher == null;
        if (document_first) channel.publish(.{ .tree = tree, .watch_failed = watch_failed });
        const branch = session.branch();
        if (document_first) {
            channel.publish(.{ .branch = branch });
        } else {
            channel.publish(.{ .tree = tree, .branch = branch, .watch_failed = watch_failed });
        }
        if (ScanJob.take(&initial.finder)) |finder|
            self.publishFinder(session.scan(finder, applied, .finder));
        selected.service(model, false);
        selected.publishMarkers(model);
        // The presentation acknowledgement may have consumed a request wake.
        // Inspect the normal queues once even if no event remains signaled.
        _ = events.signal(self.request_event);
        self.runUpdates(&session, &selected);
    }

    fn runUpdates(self: *Worker, session: *scan.Session, selected: *Selection) void {
        const model = &session.model;
        const channel = selected.channel;
        while (!self.canceled.load(.acquire)) {
            const watch_ready = session.wait(self.request_event) orelse {
                var queued = self.failRequests(error.ReadFailed);
                defer queued.deinit(self.allocator);
                channel.failPreview(error.ReadFailed);
                self.failScans(&queued, error.ReadFailed, .wait);
                channel.publish(.{ .watch_failed = true });
                return;
            };
            if (self.canceled.load(.acquire)) break;
            var update: Update = .{};
            var request = self.takeScanRequest();
            defer request.deinit(self.allocator);
            const refresh_preview = watch_ready or request.policy != null;
            if (watch_ready) {
                session.watchReady(&request, self.logger, &self.io);
                update.watch_failed = session.watcher == null;
            }
            const tree = ScanJob.take(&request.tree);
            const applied: project.Error!void = if (tree) |job|
                session.apply(&request, job)
            else {};
            const previous = selected.state.generation();
            if (tree) |job| update.tree = session.scan(job, applied, .tree);
            selected.service(model, tree != null or request.finder != null);
            const policy = model.scanPolicy();
            if (refresh_preview) {
                update.branch = session.branch();
                if (previous == selected.state.generation()) {
                    if (selected.state.refresh(model, false)) |next| channel.publish(next);
                }
            }
            if (update.tree != null or update.branch != null or update.watch_failed)
                channel.publish(update);
            if (ScanJob.take(&request.finder)) |finder|
                self.publishFinder(session.scan(finder, applied, .finder));
            selected.service(model, false);
            selected.publishMarkers(model);
            self.refreshSearch(model);
            if (policy.git_enabled and policy.git_status) self.refreshGitPanel(model, watch_ready);
            const changed = refresh_preview or selected.state.generation() != previous;
            self.history.refresh(self, model, selected.state.path(), changed);
            self.commit_files.refresh(self, model);
        }
    }
};

test {
    _ = @import("worker_watch_test.zig");
    _ = @import("worker_search.zig");
    _ = @import("worker_scan_test.zig");
    _ = @import("git_markers.zig");
}
