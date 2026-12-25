//! One cancelable request for the files a single commit changed.
const std = @import("std");
const project = @import("../root.zig");
const contract = @import("autocode_project_contract");
const Worker = @import("worker.zig").Worker;
const events = @import("../platform/windows/watcher.zig").events;
const scan = @import("../git/history/commit_files.zig").scan;

pub const Request = struct { generation: u64, commit: contract.GitOid };
pub const Result = struct {
    generation: u64,
    files: contract.GitCommitFiles,

    pub fn deinit(self: *Result) void {
        self.files.deinit();
    }
};

pub const State = struct {
    queued: ?Request = null,
    canceled: std.atomic.Value(bool) = .init(false),

    /// Replaces any queued or running request; null cancels.
    pub fn request(self: *State, worker: *Worker, next: ?Request) void {
        worker.mutex.lockUncancelable(worker.io);
        self.canceled.store(true, .release);
        self.queued = next;
        worker.pending.clearCommitFiles();
        if (worker.request_failure != null) self.fail(worker);
        worker.mutex.unlock(worker.io);
        _ = events.signal(worker.request_event);
        worker.waker.wake();
    }

    /// Called with the publication lock held.
    pub fn fail(self: *State, worker: *Worker) void {
        const next = self.queued orelse return;
        self.queued = null;
        worker.pending.clearCommitFiles();
        worker.pending.commit_files = .{ .generation = next.generation, .files = .{ .arena = .init(worker.allocator), .commit = next.commit, .status = .unavailable } };
    }

    pub fn refresh(self: *State, worker: *Worker, model: *project.Model) void {
        const current = slot: {
            worker.mutex.lockUncancelable(worker.io);
            defer worker.mutex.unlock(worker.io);
            if (worker.canceled.load(.acquire) or worker.scan_request.policy != null or !model.scanPolicy().git_enabled) return;
            const current = self.queued orelse return;
            self.queued = null;
            self.canceled.store(false, .release);
            break :slot current;
        };
        var result: Result = .{ .generation = current.generation, .files = scan(model, current.commit, &self.canceled) catch return };
        defer if (result.generation != 0) result.deinit();
        worker.mutex.lockUncancelable(worker.io);
        defer worker.mutex.unlock(worker.io);
        if (worker.canceled.load(.acquire) or self.canceled.load(.acquire)) return;
        worker.pending.clearCommitFiles();
        worker.pending.commit_files = result;
        result.generation = 0;
        worker.waker.wake();
    }
};
