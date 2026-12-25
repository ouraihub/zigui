//! Typed background work with a single owner for completions. No private thread pool.
const std = @import("std");
const task = @import("task.zig");
const TaskPool = @import("task_pool.zig").TaskPool;
const Io = std.Io;

/// One group per independent result stream. Result may be an explicit error union.
/// Work owns accepted input and must release it even when canceled. Completion owns
/// the returned value; discard receives stale or shutdown results instead.
pub fn HostTasks(
    comptime Host: type,
    comptime Input: type,
    comptime Result: type,
    comptime capacity: usize,
) type {
    if (capacity == 0) @compileError("HostTasks requires a positive capacity");
    return struct {
        const Self = @This();
        pub const Work = *const fn (Io, Input, *const task.CancelToken) Result;
        pub const Finish = *const fn (*Host, Result) void;
        pub const Ticket = struct { index: usize, generation: u64 };
        pub const SubmitError = TaskPool.SubmitError || error{WrongThread};
        const Slot = struct {
            group: *Self,
            index: usize,
            ticket: u64,
            latest: ?u64,
            input: Input,
            work: Work,
            finish: Finish,
            token: task.CancelToken = .{},
            result: Result = undefined,
        };

        host: *Host,
        pool: *TaskPool,
        owner: std.Thread.Id,
        discard: ?Finish,
        slots: [capacity]?Slot = @splat(null),
        sequence: task.Generation = .{},
        latest: task.Generation = .{},
        storage: [capacity]usize = undefined,
        ready: task.Mailbox(usize),
        draining: bool = false,
        closed: bool = false,

        // The owner alone manages slots. The mailbox publishes each worker's sole result.
        // This lock covers only the publisher count, including the tail of Waker.wake().
        mutex: Io.Mutex = .init,
        idle: Io.Condition = .init,
        workers: usize = 0,

        /// Keep this address, the host, pool and waker valid until deinit returns.
        /// Pass null for discard only if dropping a Result requires no cleanup.
        pub fn init(
            self: *Self,
            pool: *TaskPool,
            host: *Host,
            waker: ?task.Waker,
            discard: ?Finish,
        ) void {
            self.* = .{
                .host = host,
                .pool = pool,
                .owner = std.Thread.getCurrentId(),
                .discard = discard,
                .ready = undefined,
            };
            self.ready = .init(pool.io, &self.storage, waker);
        }

        pub fn run(self: *Self, input: Input, work: Work, finish: Finish) SubmitError!Ticket {
            return self.submit(input, work, finish, false);
        }

        /// Supersede older runLatest submissions only after successful admission.
        pub fn runLatest(self: *Self, input: Input, work: Work, finish: Finish) SubmitError!Ticket {
            return self.submit(input, work, finish, true);
        }

        fn submit(
            self: *Self,
            input: Input,
            work: Work,
            finish: Finish,
            latest_only: bool,
        ) SubmitError!Ticket {
            if (std.Thread.getCurrentId() != self.owner) return error.WrongThread;
            if (self.closed) return error.Closed;
            const i = for (self.slots[0..], 0..) |*slot, index| {
                if (slot.* == null) break index;
            } else return error.Full;
            const ticket = self.sequence.next();
            self.slots[i] = .{
                .group = self,
                .index = i,
                .ticket = ticket,
                .latest = if (latest_only) self.latest.value + 1 else null,
                .input = input,
                .work = work,
                .finish = finish,
            };
            const slot = &self.slots[i].?;
            self.mutex.lockUncancelable(self.pool.io);
            self.workers += 1;
            self.mutex.unlock(self.pool.io);
            self.pool.submit(.{ .ctx = slot, .run = execute, .cancel = &slot.token }) catch |err| {
                self.slots[i] = null;
                self.finished();
                return err;
            };
            if (latest_only) _ = self.latest.next();
            return .{ .index = i, .generation = ticket };
        }

        fn execute(ptr: *anyopaque, token: *task.CancelToken) void {
            const slot: *Slot = @ptrCast(@alignCast(ptr));
            const self = slot.group;
            defer self.finished();
            slot.result = slot.work(self.pool.io, slot.input, token);
            // Each accepted slot reserves exactly one mailbox entry. Never touch it after post.
            self.ready.post(slot.index) catch unreachable;
        }

        fn finished(self: *Self) void {
            const io = self.pool.io;
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            self.workers -= 1;
            if (self.workers == 0) self.idle.signal(io);
        }

        /// Cancellation is cooperative. A stale ticket never cancels a reused slot.
        pub fn cancel(self: *Self, ticket: Ticket) error{WrongThread}!bool {
            if (std.Thread.getCurrentId() != self.owner) return error.WrongThread;
            if (ticket.index >= capacity) return false;
            if (self.slots[ticket.index]) |*slot| {
                if (slot.ticket != ticket.generation) return false;
                slot.token.cancel();
                return true;
            }
            return false;
        }

        /// Deliver one bounded batch. Work submitted by callbacks belongs to a later batch.
        pub fn drain(self: *Self) error{ WrongThread, Reentrant }!usize {
            if (std.Thread.getCurrentId() != self.owner) return error.WrongThread;
            if (self.draining) return error.Reentrant;
            self.draining = true;
            defer self.draining = false;
            var batch: [capacity]usize = undefined;
            const n = self.ready.drain(&batch);
            for (batch[0..n]) |i| {
                const slot = &self.slots[i].?;
                const stale = if (slot.latest) |g| !self.latest.isCurrent(g) else false;
                const finish = if (stale or self.closed) self.discard else slot.finish;
                const result = slot.result;
                self.slots[i] = null;
                if (finish) |callback| callback(self.host, result);
            }
            return n;
        }

        /// Owner only. Stop accepting work and request cancellation without closing the pool.
        pub fn close(self: *Self) void {
            std.debug.assert(std.Thread.getCurrentId() == self.owner);
            if (self.closed) return;
            self.closed = true;
            for (&self.slots) |*item| {
                if (item.*) |*slot| slot.token.cancel();
            }
        }

        /// Call on the owner outside callbacks, before releasing the pool or the waker.
        pub fn deinit(self: *Self) void {
            std.debug.assert(!self.draining and std.Thread.getCurrentId() == self.owner);
            self.close();
            const io = self.pool.io;
            self.mutex.lockUncancelable(io);
            while (self.workers != 0) self.idle.waitUncancelable(io, &self.mutex);
            self.mutex.unlock(io);
            // Owner and non-reentrancy are preconditions above.
            _ = self.drain() catch unreachable;
            self.* = undefined;
        }
    };
}
