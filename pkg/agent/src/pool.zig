//! In-process session ownership and conservative cost accounting across runs.
const std = @import("std");
const Scope = @import("root.zig").Scope;
const Operation = @import("root.zig").Operation;
const Allocator = std.mem.Allocator;

/// Share by pointer between threads. Operations are serialized and do not introduce
/// cancellation points. Only positive charges need storage beyond session release.
pub const Pool = struct {
    allocator: Allocator,
    io: std.Io,
    ceiling_micros: ?u64,
    mutex: std.Io.Mutex = .init,
    active: std.AutoHashMapUnmanaged(Session, u64) = .empty,
    charges: std.AutoHashMapUnmanaged(Operation, u64) = .empty,
    used_micros: u64 = 0,

    const Session = struct {
        user: u64,
        project: u64,
        session: u64,

        fn from(scope: Scope) Session {
            return .{ .user = scope.user, .project = scope.project, .session = scope.session };
        }
    };

    const AcquireError = Allocator.Error || error{Busy};
    const ReserveError = Allocator.Error || error{
        UnknownPrice,
        BudgetExceeded,
        ReservationMismatch,
    };

    /// Borrow allocator and io until deinit. A null ceiling tracks known costs without a cap.
    pub fn init(allocator: Allocator, io: std.Io, ceiling_micros: ?u64) Pool {
        return .{ .allocator = allocator, .io = io, .ceiling_micros = ceiling_micros };
    }

    /// Free session and reservation storage after all users have stopped.
    pub fn deinit(self: *Pool) void {
        self.active.deinit(self.allocator);
        self.charges.deinit(self.allocator);
        self.* = undefined;
    }

    /// Claim a session until release. Even the owning run gets Busy on reentry.
    pub fn acquire(self: *Pool, scope: Scope) AcquireError!void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const entry = try self.active.getOrPut(self.allocator, Session.from(scope));
        if (entry.found_existing) return error.Busy;
        entry.value_ptr.* = scope.run;
    }

    /// Ignore stale releases. Ending a run does not refund or forget its charges.
    pub fn release(self: *Pool, scope: Scope) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const entry = self.active.getEntry(Session.from(scope)) orelse return;
        if (entry.value_ptr.* == scope.run) self.active.removeByPtr(entry.key_ptr);
    }

    /// Charge the full cap once, including on restore. A recorded charge cannot change
    /// (ReservationMismatch). UnknownPrice applies under a hard ceiling; BudgetExceeded
    /// also covers totals that cannot be represented in u64. Failures leave usage intact.
    pub fn reserve(self: *Pool, op: Operation, max_micros: ?u64) ReserveError!void {
        const charge = max_micros orelse {
            if (self.ceiling_micros != null) return error.UnknownPrice;
            return;
        };
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        if (self.charges.get(op)) |previous| {
            if (previous != charge) return error.ReservationMismatch;
            return;
        }
        if (charge == 0) return;
        const ceiling = self.ceiling_micros orelse std.math.maxInt(u64);
        if (charge > ceiling - self.used_micros) return error.BudgetExceeded;

        try self.charges.putNoClobber(self.allocator, op, charge);
        self.used_micros += charge;
    }

    /// Called only after checkpoint validation establishes distinct operations.
    pub fn restoreCharges(self: *Pool, charges: []const @import("checkpoint.zig").Charge) ReserveError!void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var total = self.used_micros;
        var count: u32 = 0;
        for (charges) |entry| {
            const cost = entry.micros orelse {
                if (self.ceiling_micros != null) return error.UnknownPrice;
                continue;
            };
            if (self.charges.get(entry.operation)) |prior| {
                if (prior != cost) return error.ReservationMismatch;
            } else if (cost != 0) {
                if (cost > (self.ceiling_micros orelse std.math.maxInt(u64)) - total) return error.BudgetExceeded;
                total += cost;
                count += 1;
            }
        }
        if (count == 0) return;
        try self.charges.ensureUnusedCapacity(self.allocator, count);
        for (charges) |entry| {
            const cost = entry.micros orelse continue;
            if (cost != 0) self.charges.putAssumeCapacity(entry.operation, cost);
        }
        self.used_micros = total;
    }

    /// Snapshot the total reserved cost in micros across all runs, including released ones.
    pub fn usage(self: *Pool) u64 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.used_micros;
    }
};

const testing = std.testing;
const test_scope: Scope = .{ .user = 1, .project = 2, .session = 3, .run = 4 };
const test_op: Operation = .{ .scope = test_scope, .step = 1, .ordinal = 1 };

// Rendezvous before touching the pool. Neither contender releases its claim during the race.
const Contender = struct {
    const Action = enum { acquire, reserve, unknown };
    const Result = (Pool.AcquireError || Pool.ReserveError)!void;

    ready: std.Io.Event = .unset,
    result: Result = undefined,

    fn run(self: *Contender, peer: *Contender, pool: *Pool, action: Action, op: Operation) void {
        self.ready.set(pool.io);
        peer.ready.waitUncancelable(pool.io);
        self.result = switch (action) {
            .acquire => pool.acquire(op.scope),
            .reserve => pool.reserve(op, 7),
            .unknown => pool.reserve(op, null),
        };
    }

    fn race(
        pool: *Pool,
        action: Action,
        first: Operation,
        second: Operation,
        expected_successes: usize,
        failure: ?anyerror,
    ) !void {
        var a: Contender = .{};
        var b: Contender = .{};
        const thread = try std.Thread.spawn(.{}, run, .{ &a, &b, pool, action, first });
        b.run(&a, pool, action, second);
        thread.join();

        var successes: usize = 0;
        for ([_]Result{ a.result, b.result }) |result| {
            if (result) |_| {
                successes += 1;
            } else |err| {
                try testing.expectEqual(failure orelse return err, err);
            }
        }
        try testing.expectEqual(expected_successes, successes);
    }
};

test "only one thread owns a session; no reentry or stale release" {
    var pool = Pool.init(testing.allocator, testing.io, null);
    defer pool.deinit();
    var next = test_op;
    next.scope.run += 1;
    try Contender.race(&pool, .acquire, test_op, next, 1, error.Busy);
    try testing.expectError(error.Busy, pool.acquire(test_scope));
    try testing.expectError(error.Busy, pool.acquire(next.scope));
    pool.release(test_scope);
    pool.release(next.scope);

    try pool.acquire(next.scope);
    pool.release(test_scope);
    try testing.expectError(error.Busy, pool.acquire(test_scope));
    try pool.acquire(.{ .user = 2, .project = 2, .session = 3, .run = 4 });
    try pool.acquire(.{ .user = 1, .project = 3, .session = 3, .run = 4 });
    try pool.acquire(.{ .user = 1, .project = 2, .session = 4, .run = 4 });
}

test "threads share one hard ceiling across sessions and reject unknown prices" {
    var pool = Pool.init(testing.allocator, testing.io, 10);
    defer pool.deinit();
    var other = test_op;
    other.scope.session += 1;
    try Contender.race(&pool, .unknown, test_op, other, 0, error.UnknownPrice);
    try testing.expectEqual(0, pool.usage());
    try Contender.race(&pool, .reserve, test_op, other, 1, error.BudgetExceeded);
    try testing.expectEqual(7, pool.usage());
}

test "concurrent duplicates and restore after release charge once at the ceiling" {
    var pool = Pool.init(testing.allocator, testing.io, 7);
    defer pool.deinit();
    try pool.acquire(test_scope);
    try Contender.race(&pool, .reserve, test_op, test_op, 2, null);
    pool.release(test_scope);
    try testing.expectEqual(7, pool.usage());
    try pool.reserve(test_op, 7);
    try testing.expectError(error.ReservationMismatch, pool.reserve(test_op, 6));
    try testing.expectError(error.UnknownPrice, pool.reserve(test_op, null));
    var next = test_op;
    next.scope.run += 1;
    try testing.expectError(error.BudgetExceeded, pool.reserve(next, 7));
    try testing.expectEqual(7, pool.usage());
}

test "uncapped accounting distinguishes step and ordinal and cannot wrap" {
    var pool = Pool.init(testing.allocator, testing.io, null);
    defer pool.deinit();
    var step = test_op;
    step.step += 1;
    var call = test_op;
    call.ordinal += 1;
    const max = std.math.maxInt(u64);
    try pool.reserve(test_op, max - 2);
    try pool.reserve(step, 1);
    try testing.expectError(error.BudgetExceeded, pool.reserve(call, 2));
    try testing.expectEqual(max - 1, pool.usage());
    try pool.reserve(call, 1);
    try pool.reserve(call, 1);
    try testing.expectEqual(max, pool.usage());
}

test "free and unknown uncapped work need no storage; allocation failure never charges" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    var pool = Pool.init(failing.allocator(), testing.io, null);
    defer pool.deinit();
    try pool.reserve(test_op, null);
    try pool.reserve(test_op, 0);
    try testing.expectError(error.OutOfMemory, pool.reserve(test_op, 1));
    try testing.expectEqual(0, pool.usage());
}
