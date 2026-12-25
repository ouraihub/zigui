//! Worker-thread workspace lifetime: stable watcher storage, readiness and traced scans.
const std = @import("std");
const base = @import("zigui_base");
const project = @import("../root.zig");
const git = @import("../git/repository.zig");
const native = @import("../platform/windows/watcher.zig");
const events = native.events;
const Handle = std.os.windows.HANDLE;
const ScanRequest = @import("scan_request.zig").ScanRequest;
const ScanJob = @import("scan_request.zig").Job;

/// Startup gate shared by the UI and worker threads.
pub const Startup = enum(u8) { collecting, preview, released };

/// Wait for a startup transition, bounding the wait only for presentation acknowledgement.
pub fn waitStartup(
    io: std.Io,
    request: Handle,
    startup: *const std.atomic.Value(Startup),
    canceled: *const std.atomic.Value(bool),
    state: Startup,
) bool {
    const deadline = if (state == .preview)
        std.Io.Timestamp.now(io, .awake).addDuration(.fromMilliseconds(500))
    else
        null;
    while (startup.load(.acquire) == state and !canceled.load(.acquire)) {
        const timeout: u32 = if (deadline) |end| timeout: {
            const remaining = end.nanoseconds - std.Io.Timestamp.now(io, .awake).nanoseconds;
            if (remaining <= 0) return true;
            const ms = @divTrunc(remaining + std.time.ns_per_ms - 1, std.time.ns_per_ms);
            break :timeout @intCast(ms);
        } else 0xffffffff;
        // Occlusion or an unavailable renderer must not stall tree loading.
        if (events.wait(&.{request}, timeout) == null) return state == .preview;
    }
    return !canceled.load(.acquire);
}

/// Pin this state on the worker thread before opening the watcher.
pub const Session = struct {
    model: project.Model,
    watcher: ?native.Watcher = null,
    batch: project.ScanOptions.BatchCallback,
    canceled: *const std.atomic.Value(bool),
    finder_canceled: *const std.atomic.Value(bool),

    /// On success owns the model and any armed watcher until deinit.
    pub fn open(
        self: *Session,
        allocator: std.mem.Allocator,
        io: std.Io,
        path: []const u8,
        job: ScanJob,
    ) project.Error!void {
        const guard = job.operation.span.trace.associatePanic();
        defer guard.restore();
        self.model = try project.Model.init(allocator, io, path, .{});
        self.watcher = native.Watcher.init(self.model.root, io, allocator) catch null;
        if (self.watcher) |*watch| watch.arm() catch {
            watch.deinit();
            self.watcher = null;
        };
        if (self.watcher == null) job.operation.warn(.watch, .unavailable);
    }

    /// Stop the session after all scans have returned.
    pub fn deinit(self: *Session) void {
        self.model.deinit();
        if (self.watcher) |*watch| watch.deinit();
        self.* = undefined;
    }

    /// Null signals terminal wait failure; true includes simultaneous request and watch wakes.
    pub fn wait(self: *Session, request: Handle) ?bool {
        const handles = [2]Handle{
            request,
            if (self.watcher) |*watch| watch.event() else request,
        };
        const count: usize = if (self.watcher != null) 2 else 1;
        const which = events.wait(handles[0..count], 0xffffffff) orelse return null;
        return which == 1 or (self.watcher != null and events.wait(handles[1..], 0) != null);
    }

    /// Attach a watcher wake to queued work, or start an independent watch trace.
    pub fn watchReady(
        self: *Session,
        request: *ScanRequest,
        logger: base.Logger,
        io: *const std.Io,
    ) void {
        if (request.tree == null) request.tree = .{
            .operation = .start(logger, io, .watch),
            .generation = request.tree_generation,
        };
        const watch = &self.watcher.?;
        const guard = request.tree.?.operation.span.trace.associatePanic();
        defer guard.restore();
        rearm(watch) catch {
            watch.deinit();
            self.watcher = null;
            request.tree.?.operation.warn(.watch, .unavailable);
        };
    }

    /// Read the branch only when requested by the installed policy.
    pub fn branch(self: *Session) git.Branch {
        const model = &self.model;
        return if (model.scanPolicy().git_enabled)
            git.branch(model.allocator, model.io, model.root)
        else
            .{};
    }

    /// Install owned policy and expansions before either scan uses the model.
    pub fn apply(self: *Session, request: *ScanRequest, job: ScanJob) project.Error!void {
        const guard = job.operation.span.trace.associatePanic();
        defer guard.restore();
        try request.apply(&self.model);
    }

    /// Tree and finder scans share the batch hook but have independent cancellation.
    pub fn scan(
        self: *Session,
        job: ScanJob,
        applied: project.Error!void,
        target: enum { tree, finder },
    ) project.ScanResult {
        const guard = job.operation.span.trace.associatePanic();
        defer guard.restore();
        applied catch |err| return job.result(err, .apply);
        return job.result(self.model.scan(if (target == .finder) .{
            .complete = true,
            .max_visited_entries = 40_000,
            .max_path_bytes = 8 * 1024 * 1024,
            .cancel = self.finder_canceled,
            .between_batches = self.batch,
        } else .{
            .cancel = self.canceled,
            .between_batches = self.batch,
        }), .scan);
    }

    fn rearm(watch: *native.Watcher) error{WatchFailed}!void {
        try watch.complete();
        try watch.arm();
    }
};
