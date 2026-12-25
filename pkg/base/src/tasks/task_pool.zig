//! Fixed-size workers for background jobs that report through `task.Mailbox`.
const std = @import("std");
const task = @import("task.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// A fixed set of threads sharing a bounded job queue. The queue's mutex protects its
/// storage and state; only the lifecycle owner initializes or destroys the pool.
pub const TaskPool = struct {
    allocator: Allocator,
    io: Io,
    threads: []std.Thread,
    storage: []Job,
    queue: Io.Queue(Job),

    /// A callback and its borrowed context and token. Cancellation is cooperative: the
    /// callback runs even if already canceled, so it can check the token and handle cleanup.
    pub const Job = struct {
        ctx: *anyopaque,
        run: *const fn (*anyopaque, *task.CancelToken) void,
        cancel: *task.CancelToken,
    };

    /// `InvalidConfig` means a zero worker count or queue capacity.
    pub const InitError = Allocator.Error || std.Thread.SpawnError || error{InvalidConfig};
    /// Submission did not enqueue the job: the queue is full or closed.
    pub const SubmitError = Io.QueueClosedError || error{Full};

    /// Starts `worker_count` threads; `capacity` bounds the number of pending jobs.
    /// Keep `self` at this address and keep `allocator` and thread-safe `io` valid until deinit.
    pub fn init(
        self: *TaskPool,
        allocator: Allocator,
        io: Io,
        worker_count: usize,
        capacity: usize,
    ) InitError!void {
        if (worker_count == 0 or capacity == 0) return error.InvalidConfig;
        const threads = try allocator.alloc(std.Thread, worker_count);
        errdefer allocator.free(threads);
        const storage = try allocator.alloc(Job, capacity);
        errdefer allocator.free(storage);

        self.* = .{
            .allocator = allocator,
            .io = io,
            .threads = threads,
            .storage = storage,
            .queue = .init(storage),
        };
        var started: usize = 0;
        errdefer {
            self.close();
            for (threads[0..started]) |thread| thread.join();
            self.* = undefined;
        }
        for (threads) |*thread| {
            thread.* = try std.Thread.spawn(.{}, worker, .{self});
            started += 1;
        }
    }

    /// Thread-safe; does not wait for queue space. Success borrows `job.ctx` and `job.cancel`
    /// until the callback returns. Set any token deadline before submission.
    pub fn submit(self: *TaskPool, job: Job) SubmitError!void {
        if (try self.queue.putUncancelable(self.io, &.{job}, 0) == 0) return error.Full;
    }

    /// Thread-safe and idempotent. Rejects new submissions while workers drain accepted jobs.
    pub fn close(self: *TaskPool) void {
        self.queue.close(self.io);
    }

    /// Closes the queue, joins the workers, and frees storage. External callers must stop
    /// using the pool first. Do not call from a job; shutdown waits for callbacks to return
    /// and does not forcibly interrupt them.
    pub fn deinit(self: *TaskPool) void {
        self.close();
        for (self.threads) |thread| thread.join();
        self.allocator.free(self.storage);
        self.allocator.free(self.threads);
        self.* = undefined;
    }

    fn worker(self: *TaskPool) void {
        while (true) {
            const job = self.queue.getOneUncancelable(self.io) catch return; // closed and empty
            job.run(job.ctx, job.cancel);
        }
    }
};

const testing = std.testing;

fn waitFor(event: *Io.Event) !void {
    try event.waitTimeout(testing.io, .{
        .duration = .{ .raw = .fromMilliseconds(5000), .clock = .awake },
    });
}

test "1000 jobs from concurrent submitters run exactly once on the pool" {
    const worker_count = 4;
    const producer_count = 8;
    const per_producer = 125;
    const Gate = struct {
        entered: std.atomic.Value(usize) = .init(0),
        all_active: Io.Event = .unset,
        release: Io.Event = .unset,
    };
    const Work = struct {
        gate: *Gate,
        calls: std.atomic.Value(usize) = .init(0),

        fn run(ctx: *anyopaque, _: *task.CancelToken) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.gate.entered.fetchAdd(1, .monotonic) + 1 == worker_count) {
                self.gate.all_active.set(testing.io);
            }
            self.gate.release.waitUncancelable(testing.io);
            _ = self.calls.fetchAdd(1, .monotonic);
        }
    };
    const Producer = struct {
        pool: *TaskPool,
        jobs: []Work,
        start: *Io.Event,
        token: *task.CancelToken,
        err: ?TaskPool.SubmitError = null,

        fn run(self: *@This()) void {
            self.start.waitUncancelable(testing.io);
            for (self.jobs) |*job| {
                self.pool.submit(.{ .ctx = job, .run = Work.run, .cancel = self.token }) catch |e| {
                    self.err = e;
                    return;
                };
            }
        }
    };

    var gate: Gate = .{};
    var token: task.CancelToken = .{};
    var jobs: [producer_count * per_producer]Work = undefined;
    for (&jobs) |*job| job.* = .{ .gate = &gate };
    var pool: TaskPool = undefined;
    try pool.init(testing.allocator, testing.io, worker_count, jobs.len);
    {
        defer pool.deinit();
        defer gate.release.set(testing.io);
        var start: Io.Event = .unset;
        var producers: [producer_count]Producer = undefined;
        {
            var threads: [producer_count]std.Thread = undefined;
            var started: usize = 0;
            defer for (threads[0..started]) |thread| thread.join();
            defer start.set(testing.io);
            for (&producers, &threads, 0..) |*producer, *thread, i| {
                producer.* = .{
                    .pool = &pool,
                    .jobs = jobs[i * per_producer ..][0..per_producer],
                    .start = &start,
                    .token = &token,
                };
                thread.* = try std.Thread.spawn(.{}, Producer.run, .{producer});
                started += 1;
            }
        }
        for (producers) |producer| if (producer.err) |err| return err;
        // Workers can't take a second job until released, so this proves simultaneous work.
        try waitFor(&gate.all_active);
    }
    for (&jobs) |*job| try testing.expectEqual(1, job.calls.load(.monotonic));
}

test "a running job observes cooperative cancellation within 50 ms" {
    const Work = struct {
        started: Io.Event = .unset,
        observed: Io.Timestamp = undefined,
        result: ?task.CancelToken.Error = null,

        fn run(ctx: *anyopaque, token: *task.CancelToken) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.started.set(testing.io);
            while (true) {
                token.check(testing.io) catch |err| {
                    self.observed = Io.Timestamp.now(testing.io, .awake);
                    self.result = err;
                    return;
                };
                std.atomic.spinLoopHint();
            }
        }
    };

    var work: Work = .{};
    var token: task.CancelToken = .{};
    token.setTimeout(testing.io, 2000); // Bound shutdown even if cancellation isn't observed.
    var pool: TaskPool = undefined;
    try pool.init(testing.allocator, testing.io, 1, 1);
    const requested = request: {
        defer pool.deinit();
        errdefer token.cancel();
        try pool.submit(.{ .ctx = &work, .run = Work.run, .cancel = &token });
        try waitFor(&work.started);
        const now = Io.Timestamp.now(testing.io, .awake);
        token.cancel();
        break :request now;
    };
    try testing.expectEqual(@as(?task.CancelToken.Error, error.Canceled), work.result);
    try testing.expect(requested.durationTo(work.observed).nanoseconds <= 50 * std.time.ns_per_ms);
}

test "a late stale result from a pool job is drained but not applied" {
    const Result = struct { generation: u64, value: u32 };
    const Mailbox = task.Mailbox(Result);
    const Wake = struct {
        fn wake(ctx: *anyopaque) void {
            const event: *Io.Event = @ptrCast(@alignCast(ctx));
            event.set(testing.io);
        }
    };
    const Work = struct {
        mailbox: *Mailbox,
        result: Result,
        release: ?*Io.Event = null,

        fn run(ctx: *anyopaque, _: *task.CancelToken) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.release) |gate| gate.waitUncancelable(testing.io);
            // The mailbox has space for both results; the drain count also checks this.
            self.mailbox.post(self.result) catch unreachable;
        }
    };

    var posted: Io.Event = .unset;
    var release_stale: Io.Event = .unset;
    var storage: [2]Result = undefined;
    var mailbox = Mailbox.init(testing.io, &storage, .{ .ptr = &posted, .wakeFn = Wake.wake });
    var generation: task.Generation = .{};
    var token: task.CancelToken = .{};
    var stale: Work = .{
        .mailbox = &mailbox,
        .result = .{ .generation = generation.next(), .value = 11 },
        .release = &release_stale,
    };
    var current: Work = undefined;
    var pool: TaskPool = undefined;
    try pool.init(testing.allocator, testing.io, 2, storage.len);
    {
        defer pool.deinit();
        defer release_stale.set(testing.io);
        try pool.submit(.{ .ctx = &stale, .run = Work.run, .cancel = &token });
        current = .{
            .mailbox = &mailbox,
            .result = .{ .generation = generation.next(), .value = 22 },
        };
        try pool.submit(.{ .ctx = &current, .run = Work.run, .cancel = &token });
        // Only the current job can wake the consumer before the stale job is released.
        try waitFor(&posted);
    }

    var results: [2]Result = undefined;
    try testing.expectEqual(results.len, mailbox.drain(&results));
    try testing.expectEqual(current.result, results[0]);
    try testing.expectEqual(stale.result, results[1]);
    var applied: ?u32 = null;
    var discarded: usize = 0;
    for (results) |result| {
        if (generation.isCurrent(result.generation)) {
            applied = result.value;
        } else {
            discarded += 1;
        }
    }
    try testing.expectEqual(@as(?u32, current.result.value), applied);
    try testing.expectEqual(1, discarded);
}

test "pool rejects full and closed queues but drains accepted jobs" {
    const Work = struct {
        started: Io.Event = .unset,
        release: Io.Event = .unset,
        calls: usize = 0,

        fn run(ctx: *anyopaque, _: *task.CancelToken) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.started.set(testing.io);
            self.release.waitUncancelable(testing.io);
            self.calls += 1;
        }
    };
    var work: Work = .{};
    var token: task.CancelToken = .{};
    const job: TaskPool.Job = .{ .ctx = &work, .run = Work.run, .cancel = &token };
    var pool: TaskPool = undefined;
    try pool.init(testing.allocator, testing.io, 1, 1);
    {
        defer pool.deinit();
        defer work.release.set(testing.io);
        try pool.submit(job);
        try waitFor(&work.started);
        try pool.submit(job);
        try testing.expectError(error.Full, pool.submit(job));
        pool.close();
        try testing.expectError(error.Closed, pool.submit(job));
    }
    try testing.expectEqual(2, work.calls);
}

fn initAndDeinit(allocator: Allocator) !void {
    var pool: TaskPool = undefined;
    try pool.init(allocator, testing.io, 1, 1);
    pool.deinit();
}

test "pool initialization releases buffers on allocation failure" {
    try testing.checkAllAllocationFailures(testing.allocator, initAndDeinit, .{});
}
