//! Temporary receive/choose targets for third-party sources. A link's detach
//! must synchronize with its outstanding offers before the operation returns.
const Io = @import("std").Io;
const msg = @import("../contracts/message.zig");
const Offer = @import("../contracts/types.zig").Offer;

pub fn Receiver(comptime T: type) type {
    return struct {
        const Self = @This();
        pub const Selection = struct { index: usize, value: T };
        pub const Link = struct {
            context: *anyopaque,
            detach: *const fn (*anyopaque) void,
        };
        pub const Source = struct {
            context: *anyopaque,
            try_receive: ?*const fn (*anyopaque) anyerror!?T = null,
            link: *const fn (*anyopaque, *Self) anyerror!Link,
        };
        const Wait = struct {
            io: Io,
            mutex: Io.Mutex = .init,
            ready: Io.Event = .unset,
            remaining: usize,
            result: ?Selection = null,
            failure: ?anyerror = null,
            peek: bool,
            available: bool = false,
        };
        wait: *Wait,
        index: usize,
        closed: bool = false,

        pub fn offerMessage(self: *Self, header: msg.MessageHeader, value: T, source: ?msg.MessageSource(T), consume_to_accept: bool) anyerror!Offer {
            if (!header.valid()) return error.InvalidHeader;
            if (consume_to_accept and source == null) return error.MissingSource;
            const w = self.wait;
            w.mutex.lockUncancelable(w.io);
            defer w.mutex.unlock(w.io);
            if (self.closed or w.ready.isSet()) return .permanently_declined;
            if (w.peek) {
                w.available = true;
                w.ready.set(w.io);
                return .declined;
            }
            const actual = if (consume_to_accept) source.?.consume(source.?.context, header) catch |err| {
                w.failure = err;
                w.ready.set(w.io);
                return .permanently_declined;
            } orelse return .not_available else value;
            w.result = .{ .index = self.index, .value = actual };
            w.ready.set(w.io);
            return .accepted;
        }
        pub fn finish(self: *Self) void {
            const w = self.wait;
            w.mutex.lockUncancelable(w.io);
            defer w.mutex.unlock(w.io);
            if (self.closed) return;
            self.closed = true;
            w.remaining -= 1;
            if (w.remaining == 0) w.ready.set(w.io);
        }
        pub fn receive(io: Io, src: Source, timeout: Io.Timeout) anyerror!T {
            return (try choose(io, &.{src}, timeout)).value;
        }
        pub fn choose(io: Io, sources: []const Source, timeout: Io.Timeout) anyerror!Selection {
            if (sources.len == 0 or sources.len > 3) return error.InvalidSourceCount;
            try io.checkCancel();
            for (sources, 0..) |src, i| {
                if (src.try_receive) |get| if (try get(src.context)) |value| return .{ .index = i, .value = value };
            }
            var w: Wait = .{ .io = io, .remaining = sources.len, .peek = false };
            try listen(&w, sources, timeout);
            return w.result orelse error.Closed;
        }
        pub fn outputAvailable(io: Io, src: Source, timeout: Io.Timeout) anyerror!bool {
            var w: Wait = .{ .io = io, .remaining = 1, .peek = true };
            try listen(&w, &.{src}, timeout);
            return w.available;
        }
        fn listen(w: *Wait, sources: []const Source, timeout: Io.Timeout) anyerror!void {
            const deadline = timeout.toDeadline(w.io);
            try w.io.checkCancel();
            var targets: [3]Self = undefined;
            var links: [3]Link = undefined;
            var n: usize = 0;
            var failure: ?anyerror = null;
            for (sources, 0..) |src, i| {
                if (w.ready.isSet()) break;
                targets[i] = .{ .wait = w, .index = i };
                links[i] = src.link(src.context, &targets[i]) catch |err| {
                    failure = err;
                    break;
                };
                n += 1;
            }
            if (failure == null) w.ready.waitTimeout(w.io, deadline) catch |err| {
                failure = err;
            };
            w.mutex.lockUncancelable(w.io);
            for (targets[0..n]) |*target| target.closed = true;
            w.mutex.unlock(w.io);
            for (links[0..n]) |link| link.detach(link.context);
            if (w.failure) |err| return err;
            if (w.available or w.result != null) return;
            if (failure) |err| return err;
        }
    };
}
