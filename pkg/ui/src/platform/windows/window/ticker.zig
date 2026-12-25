//! Waits for an animation request, then for the window's output vblank (or the compositor).
//! The worker owns each handed-off output reference and never accesses the window's swapchain.
const std = @import("std");
const base = @import("zigui_base");
const w = @import("../system/win32.zig");
const Output = @import("../render/d3d11_dxgi.zig").Output;
const Io = std.Io;

pub const Ticker = struct {
    io: Io,
    waker: base.Waker,
    thread: ?std.Thread = null,
    /// Protects the single pending tick and its output reference; never held while waiting.
    mutex: Io.Mutex = .init,
    signal: Io.Condition = .init,
    pending: bool = false,
    output: ?Output = null,
    stopping: bool = false,

    /// `self` must stay at this address until `deinit`.
    pub fn start(self: *Ticker, io: Io, waker: base.Waker) std.Thread.SpawnError!void {
        self.* = .{ .io = io, .waker = waker };
        self.thread = try std.Thread.spawn(.{}, loop, .{self});
    }

    pub fn deinit(self: *Ticker) void {
        self.mutex.lockUncancelable(self.io);
        self.stopping = true;
        self.signal.signal(self.io);
        self.mutex.unlock(self.io);
        if (self.thread) |t| t.join();
        if (self.output) |output| output.deinit();
        self.* = undefined;
    }

    /// Requests one tick. Consumes the optional output reference, even when coalesced.
    pub fn request(self: *Ticker, output: ?Output) void {
        self.mutex.lockUncancelable(self.io);
        const old = self.output;
        self.output = output;
        self.pending = true;
        self.signal.signal(self.io);
        self.mutex.unlock(self.io);
        if (old) |o| o.deinit();
    }

    fn loop(self: *Ticker) void {
        while (true) {
            self.mutex.lockUncancelable(self.io);
            while (!self.pending and !self.stopping) {
                self.signal.waitUncancelable(self.io, &self.mutex);
            }
            const stopping = self.stopping;
            const output = self.output;
            self.output = null;
            self.pending = false;
            self.mutex.unlock(self.io);
            defer if (output) |o| o.deinit();
            if (stopping) return;
            const waited = if (output) |o| o.wait() else false;
            if (!waited and w.DwmFlush() < 0) {
                Io.sleep(self.io, .fromMilliseconds(16), .awake) catch return;
            }
            self.waker.wake();
        }
    }
};

test "requests become ticks while wanted, and none after" {
    const io = std.testing.io;
    const Count = struct {
        n: std.atomic.Value(u32) = .init(0),
        fn wake(p: *anyopaque) void {
            const c: *@This() = @ptrCast(@alignCast(p));
            _ = c.n.fetchAdd(1, .monotonic);
        }
    };
    var count: Count = .{};
    var t: Ticker = undefined;
    try t.start(io, .{ .ptr = &count, .wakeFn = Count.wake });
    defer t.deinit();
    for (0..3) |i| {
        t.request(null);
        // Each request is one tick: wait for it before asking again.
        const start_time = Io.Timestamp.now(io, .awake);
        while (count.n.load(.monotonic) < i + 1) {
            const elapsed = start_time.durationTo(Io.Timestamp.now(io, .awake));
            if (elapsed.nanoseconds > std.time.ns_per_s) return error.TickTimeout;
            try Io.sleep(io, .fromMilliseconds(1), .awake);
        }
    }
    try Io.sleep(io, .fromMilliseconds(60), .awake);
    try std.testing.expectEqual(@as(u32, 3), count.n.load(.monotonic));
}
