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
