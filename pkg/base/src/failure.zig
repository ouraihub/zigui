//! What crosses a layer boundary when an operation fails: a stable code the caller branches on,
//! the trace it belongs to, and nothing else. Upstream messages, paths and secrets never ride
//! along; packages map their error sets to a `Code` at their public edge.
const std = @import("std");

/// Stable failure codes. Numbers never change meaning once released; new codes are appended.
pub const Code = enum(u16) {
    canceled = 1,
    timeout = 2,
    invalid_input = 3,
    not_configured = 4,
    unauthorized = 5,
    not_found = 6,
    conflict = 7,
    network = 8,
    storage = 9,
    unavailable = 10,
    out_of_memory = 11,
    internal = 12,
    _,

    /// `"E0008"`: the form shown to people and written to logs.
    pub fn format(code: Code, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("E{d:0>4}", .{@backingInt(code)});
    }
};

/// Correlates the log records of one user action or root operation across threads.
pub const TraceId = enum(u64) {
    none = 0,
    _,

    /// A fresh id from `random`; never `none`.
    pub fn generate(random: std.Random) TraceId {
        while (true) {
            const v = random.int(u64);
            if (v != 0) return @fromBackingInt(@intCast(v));
        }
    }

    /// Associate only the current thread's active execution with its panic record, not its
    /// ordinary log events or queued work. Use `defer` to restore once, on this thread, in
    /// LIFO order before running unrelated work. `.none` temporarily masks an outer scope.
    pub fn associatePanic(trace: TraceId) PanicAssociation {
        const previous = panic_trace;
        panic_trace = trace;
        return .{ .previous = previous };
    }

    /// For panic handlers only: a lock-free, allocation-free read of the current thread.
    pub fn currentPanic() TraceId {
        return panic_trace;
    }
};

threadlocal var panic_trace: TraceId = .none;

/// Scope token for the thread that called `TraceId.associatePanic`.
pub const PanicAssociation = struct {
    previous: TraceId,

    /// Restore the previous association before leaving the active operation's scope.
    pub fn restore(association: PanicAssociation) void {
        panic_trace = association.previous;
    }
};

pub const Failure = struct {
    code: Code,
    trace: TraceId = .none,

    pub fn init(code: Code, trace: TraceId) Failure {
        return .{ .code = code, .trace = trace };
    }
};

test "codes print as stable five-character tags" {
    var buf: [8]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try w.print("{f}", .{Code.network});
    try std.testing.expectEqualStrings("E0008", w.buffered());
}

test "generated trace ids are never none" {
    var prng = std.Random.DefaultPrng.init(0);
    for (0..1000) |_| try std.testing.expect(TraceId.generate(prng.random()) != .none);
}

test "panic association is thread-local and restores nested scopes" {
    const trace: TraceId = @fromBackingInt(0x123);
    const outer = trace.associatePanic();
    defer outer.restore();
    {
        const inner = TraceId.none.associatePanic();
        defer inner.restore();
        try std.testing.expectEqual(TraceId.none, TraceId.currentPanic());
    }
    try std.testing.expectEqual(trace, TraceId.currentPanic());

    var observed: TraceId = undefined;
    const thread = try std.Thread.spawn(.{}, struct {
        fn run(result: *TraceId) void {
            result.* = TraceId.currentPanic();
        }
    }.run, .{&observed});
    thread.join();
    try std.testing.expectEqual(TraceId.none, observed);
}
