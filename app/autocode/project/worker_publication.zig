//! Shared synchronization for request handoff, preview service and publication.
const std = @import("std");
const base = @import("zigui_base");
const project = @import("root.zig");
const previews = @import("worker_preview.zig");
const Update = @import("worker_update.zig").Update;
const ScanRequest = @import("worker_scan_request.zig").ScanRequest;
const ScanOperation = project.ScanOperation;

/// Worker-thread view of the queue. All slots are borrowed from the pinned worker.
pub const Channel = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    waker: base.Waker,
    mutex: *std.Io.Mutex,
    canceled: *const std.atomic.Value(bool),
    scan_request: *const ScanRequest,
    tree_epoch: *const u64,
    pending: *Update,
    request: *?previews.Request,

    /// Discard replaced values outside the lock, before waking the UI.
    pub fn publish(self: *const Channel, update: Update) void {
        var old: Update = .{};
        const discard: ScanOperation.Discard = blk: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            const canceled = self.canceled.load(.acquire);
            if (update.branch) |branch| self.pending.branch = branch;
            if (update.tree) |tree| {
                if (!canceled and tree.generation == self.tree_epoch.*) {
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
                    if (update.git == null) {
                        old.git = self.pending.git;
                        self.pending.git = null;
                    }
                }
                if (update.git) |marks| {
                    old.git = self.pending.git;
                    self.pending.git = marks;
                    self.pending.git_generation = update.git_generation;
                    self.pending.git_version = update.git_version;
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

    /// During scanning leave queued requests alone until their policy is installed.
    pub fn takeRequest(self: *const Channel, during_scan: bool) ?previews.Request {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (during_scan and (self.canceled.load(.acquire) or self.scan_request.policy != null))
            return null;
        const request = self.request.*;
        self.request.* = null;
        return request;
    }

    /// End a queued preview when initialization or waiting fails.
    pub fn failPreview(self: *const Channel, err: project.Error) void {
        const item = self.takeRequest(false) orelse return;
        defer self.allocator.free(item.path);
        self.publish(.{ .preview = .{ .failure = err }, .generation = item.generation });
    }
};

/// The active selection is confined to the worker and its synchronous scan callbacks.
pub const Selection = struct {
    channel: *const Channel,
    state: previews.Selection,

    /// Transfer any selection queued during scanning into the active slot.
    pub fn service(self: *Selection, model: *project.Model, defer_markers: bool) void {
        const item = self.channel.takeRequest(true) orelse return;
        self.channel.publish(self.state.select(model, item, defer_markers));
    }

    /// Keep selection latency bounded without doing Git I/O inside a tree scan.
    pub fn betweenBatches(context: *anyopaque, model: *project.Model) void {
        const self: *Selection = @ptrCast(@alignCast(context));
        self.service(model, true);
    }

    /// Skip a deferred re-read after cancellation, reconfiguration, or a new selection.
    pub fn publishMarkers(self: *Selection, model: *project.Model) void {
        const version = self.state.takeVersion() orelse return;
        const channel = self.channel;
        {
            channel.mutex.lockUncancelable(channel.io);
            defer channel.mutex.unlock(channel.io);
            if (channel.request.* != null or channel.scan_request.policy != null or
                channel.canceled.load(.acquire)) return;
        }
        if (self.state.deferredMarkers(model, version)) |update| channel.publish(update);
    }
};
