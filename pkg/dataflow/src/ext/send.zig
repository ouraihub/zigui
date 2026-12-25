//! A caller-owned one-shot source for a delegate target. Keep it alive until
//! both send() and any postponed user of the source have returned.
const std = @import("std");
const Io = std.Io;
const Offer = @import("../contracts/types.zig").Offer;
const Header = @import("../contracts/message.zig").MessageHeader;

pub fn SendOffer(comptime T: type) type {
    return struct {
        const Self = @This();
        pub const Target = struct {
            context: *anyopaque,
            offer: *const fn (*anyopaque, Header, T, ?*Self, bool) anyerror!Offer,
        };
        const State = enum { idle, offered, reserved, retry, consumed, closed };
        io: Io,
        value: T,
        mutex: Io.Mutex = .init,
        changed: Io.Condition = .init,
        state: State = .idle,
        header: Header = .{},
        canceled: bool = false,

        pub fn init(io: Io, value: T) Self {
            return .{ .io = io, .value = value };
        }
        fn lock(self: *Self) void {
            self.mutex.lockUncancelable(self.io);
        }
        fn unlock(self: *Self) void {
            self.mutex.unlock(self.io);
        }
        fn validate(self: *Self, header: Header) !void {
            if (!header.valid() or self.header.id != header.id) return error.InvalidHeader;
        }
        pub fn reserve(self: *Self, header: Header) !bool {
            self.lock();
            defer self.unlock();
            try self.validate(header);
            if (self.canceled or self.state != .offered) return false;
            self.state = .reserved;
            return true;
        }
        pub fn release(self: *Self, header: Header) !void {
            self.lock();
            defer self.unlock();
            try self.validate(header);
            if (self.state != .reserved) return error.NotReserved;
            self.state = .retry;
            self.changed.broadcast(self.io);
        }
        pub fn consume(self: *Self, header: Header) !?T {
            self.lock();
            defer self.unlock();
            try self.validate(header);
            if (self.state != .reserved and (self.canceled or self.state != .offered)) return null;
            self.state = .consumed;
            self.changed.broadcast(self.io);
            return self.value;
        }
        pub fn cancel(self: *Self) void {
            self.lock();
            defer self.unlock();
            self.canceled = true;
            self.changed.broadcast(self.io);
        }
        /// Callbacks run outside the mutex. A reserved transfer owns the next
        /// decision even after cancellation: consume wins, release cancels.
        pub fn send(self: *Self, target: Target, timeout: Io.Timeout) anyerror!bool {
            const deadline = timeout.toDeadline(self.io);
            try self.mutex.lock(self.io);
            defer self.unlock();
            if (self.state != .idle) return error.AlreadyStarted;
            self.state = .retry;
            defer if (self.state != .consumed) {
                self.state = .closed;
            };
            if (self.canceled) return error.Canceled;
            try self.io.checkCancel();
            self.header = .{ .id = 1 };
            self.unlock();
            const direct = target.offer(target.context, self.header, self.value, null, false);
            self.lock();
            switch (try direct) {
                .accepted => {
                    self.state = .consumed;
                    return true;
                },
                .permanently_declined => return false,
                .declined => {},
                else => return error.InvalidOffer,
            }
            while (!self.canceled) {
                self.state = .offered;
                self.header.id += 1;
                self.unlock();
                const result = target.offer(target.context, self.header, self.value, self, true);
                self.lock();
                if (self.state == .consumed) return true;
                switch (try result) {
                    .accepted => return error.NotConsumed,
                    .declined, .permanently_declined, .not_available => return false,
                    .postponed => {},
                }
                var failure: ?anyerror = null;
                while (self.state == .reserved or (self.state == .offered and !self.canceled)) {
                    if (self.canceled) {
                        self.changed.waitUncancelable(self.io, &self.mutex);
                    } else self.changed.waitTimeout(self.io, &self.mutex, deadline) catch |err| {
                        failure = err;
                        self.canceled = true;
                    };
                }
                if (self.state == .consumed) return true;
                if (failure) |err| return err;
                if (self.state == .retry) try self.io.checkCancel();
            }
            return error.Canceled;
        }
    };
}
