//! Background work without an async runtime: a worker checks a `CancelToken`, posts its
//! result to a bounded `Mailbox`, and the mailbox wakes the UI thread through a `Waker`. The
//! UI drains the mailbox before building a frame and keeps only results of the current
//! `Generation`, so a stale answer never overwrites a newer request's.
const std = @import("std");
const Io = std.Io;

/// Asks a host (a window, a Tester) for a frame. Callable from any thread; many calls before
/// the frame runs are one frame.
pub const Waker = struct {
    ptr: *anyopaque,
    wakeFn: *const fn (*anyopaque) void,

    pub fn wake(w: Waker) void {
        w.wakeFn(w.ptr);
    }
};

/// Shared by the requester and the worker; the requester owns it and keeps it alive until
/// the worker has finished.
pub const CancelToken = struct {
    canceled: std.atomic.Value(bool) = .init(false),
    /// Monotonic deadline, nanoseconds; null for none.
    deadline_ns: ?i96 = null,

    pub const Error = error{ Canceled, Timeout };

    pub fn cancel(t: *CancelToken) void {
        t.canceled.store(true, .release);
    }

    pub fn isCanceled(t: *const CancelToken) bool {
        return t.canceled.load(.acquire);
    }

    /// Gives the work `ms` milliseconds from now, by `io`'s monotonic clock.
    pub fn setTimeout(t: *CancelToken, io: Io, ms: u32) void {
        const now = Io.Timestamp.now(io, .awake).nanoseconds;
        t.deadline_ns = now + @as(i96, ms) * std.time.ns_per_ms;
    }

    /// `error.Canceled` once canceled, `error.Timeout` past the deadline. Cancel wins: a
    /// worker canceled after its deadline reports the cancel the user asked for.
    pub fn check(t: *const CancelToken, io: Io) Error!void {
        if (t.isCanceled()) return error.Canceled;
        if (t.deadline_ns) |d| {
            if (Io.Timestamp.now(io, .awake).nanoseconds >= d) return error.Timeout;
        }
    }
};

/// Counts requests of one kind (a search, a model sync). A result carries the generation it
/// was asked for; the UI keeps it only if no newer request was made since.
pub const Generation = struct {
    value: u64 = 0,

    /// A new request: results of earlier ones become stale.
    pub fn next(g: *Generation) u64 {
        g.value += 1;
        return g.value;
    }

    pub fn isCurrent(g: Generation, v: u64) bool {
        return g.value == v;
    }
};

/// A bounded queue from worker threads to the UI thread. `post` never blocks on the UI and
/// fails with `error.Full` instead of growing, so a stuck UI cannot exhaust memory: the
/// sender decides to merge, drop or retry. Each successful post wakes the UI.
pub fn Mailbox(comptime T: type) type {
    return struct {
        const Self = @This();

        io: Io,
        mutex: Io.Mutex = .init,
        buf: []T,
        head: usize = 0,
        len: usize = 0,
        waker: ?Waker = null,

        pub const PostError = error{Full};

        /// `storage` is the queue's capacity, borrowed for the mailbox's life.
        pub fn init(io: Io, storage: []T, waker: ?Waker) Self {
            std.debug.assert(storage.len > 0);
            return .{ .io = io, .buf = storage, .waker = waker };
        }

        pub fn post(m: *Self, item: T) PostError!void {
            {
                m.mutex.lockUncancelable(m.io);
                defer m.mutex.unlock(m.io);
                if (m.len == m.buf.len) return error.Full;
                m.buf[(m.head + m.len) % m.buf.len] = item;
                m.len += 1;
            }
            if (m.waker) |w| w.wake();
        }

        /// Moves every queued item into `out` (up to its length), oldest first; returns how
        /// many. UI thread only.
        pub fn drain(m: *Self, out: []T) usize {
            m.mutex.lockUncancelable(m.io);
            defer m.mutex.unlock(m.io);
            const n = @min(out.len, m.len);
            for (out[0..n]) |*o| {
                o.* = m.buf[m.head];
                m.head = (m.head + 1) % m.buf.len;
            }
            m.len -= n;
            return n;
        }
    };
}

const testing = std.testing;

test "cancel beats timeout, and a fresh token passes" {
    var t: CancelToken = .{};
    try t.check(testing.io);
    t.setTimeout(testing.io, 0);
    try testing.expectError(error.Timeout, t.check(testing.io));
    t.cancel();
    try testing.expectError(error.Canceled, t.check(testing.io));
}

test "only the latest generation's result is current" {
    var g: Generation = .{};
    const first = g.next();
    const second = g.next();
    try testing.expect(!g.isCurrent(first));
    try testing.expect(g.isCurrent(second));
}

test "many threads post to one mailbox and nothing is lost or doubled" {
    const n_threads = 8;
    const per_thread = 125;
    var storage: [n_threads * per_thread]u32 = undefined;
    const Wake = struct {
        count: std.atomic.Value(u32) = .init(0),
        fn wake(p: *anyopaque) void {
            const s: *@This() = @ptrCast(@alignCast(p));
            _ = s.count.fetchAdd(1, .monotonic);
        }
    };
    var wakes: Wake = .{};
    var mb = Mailbox(u32).init(testing.io, &storage, .{ .ptr = &wakes, .wakeFn = Wake.wake });
    const Worker = struct {
        fn run(m: *Mailbox(u32), base: u32) void {
            // The mailbox holds every item all threads post: Full cannot happen here.
            for (0..per_thread) |i| m.post(base + @as(u32, @intCast(i))) catch unreachable;
        }
    };
    var threads: [n_threads]std.Thread = undefined;
    for (&threads, 0..) |*th, i| {
        th.* = try std.Thread.spawn(.{}, Worker.run, .{ &mb, @as(u32, @intCast(i * per_thread)) });
    }
    for (threads) |th| th.join();
    var out: [n_threads * per_thread]u32 = undefined;
    const got = mb.drain(&out);
    try testing.expectEqual(out.len, got);
    std.mem.sortUnstable(u32, &out, {}, std.sort.asc(u32));
    for (out, 0..) |v, i| try testing.expectEqual(@as(u32, @intCast(i)), v);
    try testing.expectEqual(@as(u32, n_threads * per_thread), wakes.count.load(.monotonic));
    try testing.expectError(error.Full, blk: {
        for (0..storage.len) |_| try mb.post(0);
        break :blk mb.post(0);
    });
}
