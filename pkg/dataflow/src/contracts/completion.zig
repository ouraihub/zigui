//! Published after the last worker has been joined, not when admission closes.
const std = @import("std");
const Status = @import("types.zig").Status;
const Io = std.Io;

pub const Completion = struct {
    state: std.atomic.Value(Status) = .init(.active),
    event: Io.Event = .unset,
    failures: [8]anyerror = undefined,
    count: usize = 0,

    pub fn status(self: *const Completion) Status {
        return self.state.load(.acquire);
    }

    pub fn finished(self: *const Completion) bool {
        return switch (self.status()) {
            .active, .completing => false,
            else => true,
        };
    }

    /// Immutable until graph destruction. Empty while callbacks may still return.
    pub fn errors(self: *const Completion) []const anyerror {
        if (!self.finished()) return &.{};
        return self.failures[0..self.count];
    }

    pub fn cause(self: *const Completion) ?anyerror {
        const list = self.errors();
        return if (list.len > 0) list[0] else null;
    }

    pub const WaitError = error{ Faulted, Canceled };
    pub fn wait(self: *Completion, io: Io) WaitError!void {
        self.event.waitUncancelable(io);
        try self.result();
    }

    pub fn waitTimeout(
        self: *Completion,
        io: Io,
        timeout: Io.Timeout,
    ) (WaitError || error{Timeout})!void {
        try self.event.waitTimeout(io, timeout);
        try self.result();
    }

    fn result(self: *const Completion) WaitError!void {
        switch (self.status()) {
            .faulted => return error.Faulted,
            .canceled => return error.Canceled,
            .completed => {},
            else => unreachable,
        }
    }
};
