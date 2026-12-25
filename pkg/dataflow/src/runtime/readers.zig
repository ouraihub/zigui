//! Caller-owned receive records, in registration (not worker start) order.
const Io = @import("std").Io;
const Source = @import("links.zig").Source;

pub fn Readers(comptime T: type) type {
    return struct {
        const Self = @This();
        first: ?*Request = null,
        last: ?*Request = null,

        pub const Request = struct {
            owner: ?*Source(T) = null,
            next: ?*Request = null,
            prev: ?*Request = null,
            result: error{ Closed, Canceled }!T = error.Closed,
            done: Io.Event = .unset,

            pub fn cancel(self: *Request) void {
                const source = self.owner orelse return;
                const g = source.node.graph;
                g.lock();
                defer g.unlock();
                if (!self.done.isSet()) self.resolve(error.Canceled);
            }
            /// Timed out registrations are removed before returning. A committed
            /// delivery always wins the race with timeout or caller cancellation.
            pub fn wait(self: *Request, timeout: Io.Timeout) error{ Closed, Canceled, Timeout, NotRegistered }!T {
                const source = self.owner orelse return error.NotRegistered;
                const g = source.node.graph;
                self.done.waitTimeout(g.io, timeout) catch |err| {
                    self.cancel();
                    if (self.result) |value| return value else |cause| {
                        if (cause == error.Canceled) return err;
                        return cause;
                    }
                };
                // The producer may still be returning from Event.set.
                g.lock();
                defer g.unlock();
                return self.result;
            }
            fn resolve(self: *Request, result: error{ Closed, Canceled }!T) void {
                const source = self.owner.?;
                const q = &source.readers;
                if (self.prev) |prev| prev.next = self.next else q.first = self.next;
                if (self.next) |next| next.prev = self.prev else q.last = self.prev;
                self.result = result;
                self.done.set(source.node.graph.io);
            }
        };
        pub fn attach(self: *Self, source: *Source(T), request: *Request) error{AlreadyRegistered}!void {
            if (request.owner != null) return error.AlreadyRegistered;
            request.owner = source;
            request.prev = self.last;
            if (self.last) |tail| tail.next = request else self.first = request;
            self.last = request;
        }
        pub fn deliver(self: *Self, source: *Source(T)) bool {
            var moved = false;
            while (self.first) |head| {
                if (!source.available()) break;
                const value = source.ring.first();
                if (!source.retain) source.commit();
                head.resolve(if (source.clone) |clone| clone(value) else value);
                moved = true;
            }
            return moved;
        }
        pub fn close(self: *Self) void {
            while (self.first) |head| head.resolve(error.Closed);
        }
    };
}
