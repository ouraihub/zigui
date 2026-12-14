const std = @import("std");

pub const capacity = 3;
pub const Intent = enum { reserve, release };
pub const Failure = error{ Full, Empty };

/// One counter shared by UI and HTTP workers. It publishes no other data.
pub const Seats = struct {
    reserved: std.atomic.Value(u32) = .init(0),

    pub fn init() Seats {
        return .{};
    }

    pub fn count(self: *const Seats) u32 {
        return self.reserved.load(.monotonic);
    }

    pub fn apply(self: *Seats, intent: Intent) Failure!u32 {
        var current = self.count();
        while (true) {
            const next = switch (intent) {
                .reserve => if (current == capacity) return error.Full else current + 1,
                .release => if (current == 0) return error.Empty else current - 1,
            };
            current = self.reserved.cmpxchgWeak(current, next, .monotonic, .monotonic) orelse return next;
        }
    }
};
