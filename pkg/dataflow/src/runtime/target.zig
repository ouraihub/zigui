//! Target ports. Pending send records live on the blocked caller's stack.
const std = @import("std");
const Io = std.Io;
const c = @import("../contracts/types.zig");
const Node = @import("graph.zig").Node;
const Source = @import("links.zig").Source;
const message = @import("../contracts/message.zig");

pub fn Target(comptime T: type) type {
    return struct {
        const Self = @This();
        pub const Pending = struct {
            value: T,
            next: ?*Pending = null,
            source: ?*Source(T) = null,
            taken: bool = false,
            token: ?*const c.Token = null,
            external: ?message.MessageSource(T) = null,
            header: message.MessageHeader = .{},
            held: bool = false,
            retired: bool = false,

            pub fn reserveExternal(p: *Pending, n: *Node) bool {
                const src = p.external orelse return true;
                p.held = src.reserve(src.context, p.header) catch |err| {
                    p.retired = true;
                    n.stop(.faulted, err);
                    return false;
                };
                p.retired = !p.held;
                return p.held;
            }
            pub fn releaseExternal(p: *Pending, n: *Node) void {
                if (!p.held) return;
                const src = p.external.?;
                p.held = false;
                p.retired = true;
                src.release(src.context, p.header) catch |err| n.stop(.faulted, err);
            }
            pub fn consumeExternal(p: *Pending, n: *Node) bool {
                const src = p.external orelse return true;
                p.held = false;
                p.retired = true;
                p.value = src.consume(src.context, p.header) catch |err| {
                    n.stop(.faulted, err);
                    return false;
                } orelse {
                    n.stop(.faulted, error.ReservationLost);
                    return false;
                };
                return true;
            }

            pub fn canceled(p: *const Pending) bool {
                return p.retired or (if (p.token) |tok| tok.requested.load(.acquire) else false);
            }
        };
        node: *Node,
        put: *const fn (*Self, T) c.Offer,
        admit: ?*const fn (*Self) c.Offer = null,
        close: ?*const fn (*Self) void = null,
        closed: bool = false,
        offer_failure: ?anyerror = null,
        first: ?*Pending = null,
        last: ?*Pending = null,

        /// A postponed source's context must remain valid until consumed or released.
        pub fn offerMessage(self: *Self, header: message.MessageHeader, value: T, source: ?message.MessageSource(T), consume_to_accept: bool) anyerror!c.Offer {
            return @import("negotiation.zig").External(T).offer(self, header, value, source, consume_to_accept);
        }
        pub fn fault(self: *Self, cause: anyerror) void {
            self.node.fault(cause);
        }
        pub fn complete(self: *Self) void {
            const g = self.node.graph;
            g.lock();
            defer g.unlock();
            self.finish(null);
            g.pump();
        }
        pub fn finish(self: *Self, err: ?anyerror) void {
            if (self.closed or self.node.discard_sink) return;
            self.closed = true;
            if (err) |e| return self.node.stop(.faulted, e);
            if (self.close) |end| end(self) else self.node.stop(.completed, null);
        }
        pub fn open(self: *Self) bool {
            return !self.closed and self.node.active();
        }
        pub fn offerLocked(self: *Self, value: T) c.Offer {
            if (!self.open()) return .permanently_declined;
            if (self.admit) |check| {
                const state = check(self);
                if (state != .accepted) return state;
            }
            return self.commitAdmitted(value);
        }
        /// Requires a successful capacity check under the same graph lock.
        pub fn commitAdmitted(self: *Self, value: T) c.Offer {
            const result = self.put(self, value);
            if (result == .accepted) self.accepted();
            return result;
        }
        fn accepted(self: *Self) void {
            self.node.counters.accepted += 1;
            const m = &self.node.counters;
            m.peak_queued = @max(m.peak_queued, m.queued);
            self.node.trace(.accepted);
        }
        /// No capacity wait, and no execution delegate runs on the producer.
        pub fn post(self: *Self, value: T) c.PostError!void {
            const g = self.node.graph;
            g.lock();
            defer g.unlock();
            switch (self.offerLocked(value)) {
                .accepted => g.pump(),
                .permanently_declined => {
                    if (self.offer_failure != null) g.pump();
                    return error.Closed;
                },
                else => return error.Full,
            }
        }
        pub fn send(self: *Self, io: Io, value: T) c.SendError!void {
            self.sendTimeout(io, value, .none) catch |e| switch (e) {
                error.Timeout => unreachable,
                else => |err| return err,
            };
        }
        /// The transfer wins a race with cancellation. Failure never transfers a value.
        pub fn sendTimeout(
            self: *Self,
            io: Io,
            value: T,
            timeout: Io.Timeout,
        ) (c.SendError || error{Timeout})!void {
            return self.wait(io, value, timeout, null);
        }
        /// For a worker sending into another stage. Neither endpoint owns the other.
        pub fn sendWithToken(
            self: *Self,
            token: *const c.Token,
            value: T,
            timeout: Io.Timeout,
        ) (c.SendError || error{ Timeout, DifferentGraph })!void {
            if (token.graph != self.node.graph) return error.DifferentGraph;
            return self.wait(self.node.graph.io, value, timeout, token);
        }
        fn wait(
            self: *Self,
            io: Io,
            value: T,
            timeout: Io.Timeout,
            token: ?*const c.Token,
        ) (c.SendError || error{Timeout})!void {
            const deadline = timeout.toDeadline(io);
            const g = self.node.graph;
            try g.mutex.lock(io);
            defer g.unlock();
            try io.checkCancel();
            var pending: Pending = .{ .value = value, .token = token };
            defer if (!pending.taken) self.withdraw(&pending);
            while (self.open()) {
                if (token) |tok| try tok.check();
                if (!self.contains(&pending)) switch (self.offerLocked(value)) {
                    .accepted => return g.pump(),
                    .permanently_declined => {
                        if (self.offer_failure != null) g.pump();
                        return error.Closed;
                    },
                    .postponed => {
                        self.enqueue(&pending);
                        g.pump();
                        if (pending.taken) return;
                        if (!self.open()) return error.Closed;
                    },
                    .declined, .not_available => {},
                };
                g.changed.waitTimeout(io, &g.mutex, deadline) catch |err| {
                    if (pending.taken) return;
                    return err;
                };
                if (pending.taken) return;
            }
            return error.Closed;
        }
        pub fn contains(self: *Self, p: *Pending) bool {
            return self.last == p or p.next != null;
        }
        pub fn enqueue(self: *Self, p: *Pending) void {
            if (self.contains(p)) return;
            self.node.counters.postponed += 1;
            if (self.last) |tail| tail.next = p else self.first = p;
            self.last = p;
        }
        pub fn withdraw(self: *Self, p: *Pending) void {
            if (!self.contains(p)) return;
            var prev: ?*Pending = null;
            var it = self.first;
            while (it) |item| : (it = item.next) {
                if (p == item) {
                    if (prev) |before| before.next = item.next else self.first = item.next;
                    if (self.last == item) self.last = prev;
                    item.next = null;
                    return;
                }
                prev = item;
            }
        }
        /// Non-greedy group commit. Only called after all participants are reserved.
        pub fn consume(self: *Self, p: *Pending) T {
            const value = p.value;
            self.withdraw(p);
            p.taken = true;
            if (p.source) |source| source.commit();
            self.accepted();
            return value;
        }
    };
}
