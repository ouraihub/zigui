//! One independently cancelable history subscription on the project worker.
const std = @import("std");
const project = @import("root.zig");
const Worker = @import("worker.zig").Worker;
const events = @import("platform/windows/watcher.zig").events;
const Result = @import("worker_update.zig").History;

pub const State = struct {
    pub const Request = struct { generation: u64, graph: bool, blame: bool };
    subscription: ?Request = null,
    queued: bool = false,
    canceled: std.atomic.Value(bool) = .init(false),

    pub fn request(self: *State, worker: *Worker, next: ?Request) void {
        worker.mutex.lockUncancelable(worker.io);
        self.canceled.store(true, .release);
        self.subscription = next;
        self.queued = next != null;
        worker.pending.clearHistory();
        if (worker.request_failure != null) self.fail(worker);
        worker.mutex.unlock(worker.io);
        _ = events.signal(worker.request_event);
        worker.waker.wake();
    }

    /// Called with the publication lock held.
    pub fn fail(self: *State, worker: *Worker) void {
        const next = self.subscription orelse return;
        worker.pending.clearHistory();
        worker.pending.history = .{ .generation = next.generation };
        if (next.graph) worker.pending.history.?.graph = .{ .arena = .init(worker.allocator), .status = .unavailable };
        self.queued = false;
    }

    pub fn refresh(self: *State, worker: *Worker, model: *project.Model, path: ?[]const u8, changed: bool) void {
        const current = request_slot: {
            worker.mutex.lockUncancelable(worker.io);
            defer worker.mutex.unlock(worker.io);
            if (worker.canceled.load(.acquire) or worker.scan_request.policy != null or !model.scanPolicy().git_enabled) return;
            const current = self.subscription orelse return;
            if (!changed and !self.queued) return;
            self.queued = false;
            self.canceled.store(false, .release);
            break :request_slot current;
        };
        var result: Result = .{ .generation = current.generation };
        defer result.deinit();
        if (current.graph) result.graph = project.git_history.scan(model, &self.canceled) catch return;
        if (current.blame) if (path) |name| {
            if (model.readCheckedPreview(name, 256 * 1024, true)) |preview| {
                defer worker.allocator.free(preview.bytes);
                if (!preview.linked) result.blame = project.git_history.blame(model, name, preview.bytes, &self.canceled) catch return;
            } else |_| {}
        };
        {
            worker.mutex.lockUncancelable(worker.io);
            defer worker.mutex.unlock(worker.io);
            if (worker.canceled.load(.acquire) or self.canceled.load(.acquire)) return;
            worker.pending.clearHistory();
            worker.pending.history = result;
            result = .{ .generation = current.generation };
        }
        worker.waker.wake();
    }
};
