const std = @import("std");
const api = @import("../model/types.zig");
const Io = std.Io;

/// A stack-stable owner for the v5 synchronous Fire path. The worker retains the
/// event and transition on its own stack until all borrowed callback futures finish.
pub fn SyncCall(comptime M: type) type {
    return struct {
        const Self = @This();
        const Future = Io.Future(api.FireError!api.FireResult);
        signal: Io.Event = .unset,
        suspended: bool = false,
        io: Io = undefined,
        future: ?Future = null,

        /// Only the worker writes suspended. Signal once, before the first real wait,
        /// or on completion if the selector and every callback returned inline.
        pub fn suspendOnce(self: *Self) void {
            if (self.suspended) return;
            self.suspended = true;
            self.signal.set(self.io);
        }

        fn run(self: *Self, machine: *M, event: M.Input) api.FireError!api.FireResult {
            machine.sync_call = self;
            defer {
                machine.sync_call = null;
                if (!self.suspended) self.signal.set(self.io);
            }
            return machine.fire(event);
        }

        /// null means the operation still owns the machine. Call finish before
        /// accessing the machine/context again, moving this handle, or leaving scope.
        pub fn start(
            self: *Self,
            machine: *M,
            io: Io,
            event: M.Input,
        ) (api.FireError || Io.ConcurrentError)!?api.FireResult {
            if (self.future != null or machine.firing or machine.in_lifecycle)
                return error.Reentrant;
            self.* = .{ .io = io };
            self.future = try io.concurrent(run, .{ self, machine, event });
            self.signal.waitUncancelable(io);
            if (self.suspended) return null;
            return try self.finish();
        }

        pub fn finish(self: *Self) api.FireError!api.FireResult {
            const future = if (self.future) |*f| f else return error.NoPendingCall;
            defer self.future = null;
            return future.await(self.io);
        }
    };
}
