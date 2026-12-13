//! Finder job epochs and cancellation, guarded by the project worker mutex.
const std = @import("std");
const project = @import("root.zig");
const ScanRequest = @import("worker_scan_request.zig").ScanRequest;
const ScanJob = @import("worker_scan_request.zig").Job;
const ScanOperation = project.ScanOperation;
const Update = @import("worker_update.zig").Update;

/// Owns requests and results detached under the lock. Finish traces after unlocking.
pub const Invalidation = struct {
    job: ?ScanJob,
    result: ?project.ScanResult,

    /// Discard detached inputs and outputs once, outside the worker lock.
    pub fn discard(self: *Invalidation, reason: ScanOperation.Discard) void {
        if (self.job) |*job| job.operation.discard(reason);
        if (self.result) |*result| result.discard(reason);
    }
};

/// Only the worker thread clears the cancellation flag when taking a new job.
pub const State = struct {
    epoch: u64 = 0,
    canceled: std.atomic.Value(bool) = .init(false),
    reason: ScanOperation.Discard = .superseded,

    /// Invalidate the queued, in-flight and published finder snapshots together.
    pub fn invalidate(
        self: *State,
        request: *ScanRequest,
        pending: *Update,
        reason: ScanOperation.Discard,
    ) Invalidation {
        self.epoch +%= 1;
        if (!self.canceled.swap(true, .acq_rel)) self.reason = reason;
        const previous: Invalidation = .{
            .job = ScanJob.take(&request.finder),
            .result = pending.finder,
        };
        pending.finder = null;
        return previous;
    }

    /// Return a reason if the caller must discard the stale result after unlocking.
    pub fn publish(
        self: *State,
        pending: *Update,
        result: project.ScanResult,
        stopped: bool,
    ) ?ScanOperation.Discard {
        if (stopped) return .canceled;
        if (self.epoch != result.generation) return self.reason;
        std.debug.assert(pending.finder == null);
        pending.finder = result;
        return null;
    }
};
