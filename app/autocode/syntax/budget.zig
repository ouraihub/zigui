const std = @import("std");

pub const Budget = struct {
    io: std.Io,
    deadline: i96,
    ticks: u8 = 0,

    pub fn start(io: std.Io) Budget {
        const now = std.Io.Timestamp.now(io, .awake).nanoseconds;
        return .{ .io = io, .deadline = now + 200 * std.time.ns_per_ms };
    }

    pub fn expired(b: *const Budget) bool {
        return std.Io.Timestamp.now(b.io, .awake).nanoseconds >= b.deadline;
    }

    pub fn tick(b: *Budget) bool {
        b.ticks +%= 1;
        return b.ticks == 0 and b.expired();
    }
};
