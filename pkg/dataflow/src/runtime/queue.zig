//! The worker inbox synchronizes independently; output rings use the graph lock.
const std = @import("std");
const c = @import("../contracts/types.zig");
const Io = std.Io;

pub fn Queue(comptime T: type) type {
    return struct {
        const Self = @This();
        allocator: std.mem.Allocator,
        io: Io,
        storage: []T,
        queue: Io.Queue(T),

        pub fn init(a: std.mem.Allocator, io: Io, capacity: usize) c.InitError!Self {
            if (capacity == 0) return error.InvalidOptions;
            const storage = try a.alloc(T, capacity);
            return .{ .allocator = a, .io = io, .storage = storage, .queue = .init(storage) };
        }
        pub fn deinit(self: *Self) void {
            self.close();
            self.allocator.free(self.storage);
        }
        pub fn close(self: *Self) void {
            self.queue.close(self.io);
        }
        pub fn post(self: *Self, value: T) c.PostError!void {
            if (try self.queue.putUncancelable(self.io, &.{value}, 0) == 0) return error.Full;
        }
        pub fn take(self: *Self) ?T {
            return self.queue.getOneUncancelable(self.io) catch null;
        }
    };
}

/// Fixed capacity; caller holds the graph lock. No allocation on transfer.
pub fn Ring(comptime T: type) type {
    return struct {
        const Self = @This();
        data: []T,
        head: usize = 0,
        len: usize = 0,

        pub fn init(a: std.mem.Allocator, capacity: usize) std.mem.Allocator.Error!Self {
            return .{ .data = try a.alloc(T, capacity) };
        }
        pub fn full(self: Self) bool {
            return self.len == self.data.len;
        }
        pub fn append(self: *Self, item: T) void {
            std.debug.assert(!self.full());
            self.data[(self.head + self.len) % self.data.len] = item;
            self.len += 1;
        }
        pub fn first(self: Self) T {
            std.debug.assert(self.len > 0);
            return self.data[self.head];
        }
        pub fn pop(self: *Self) T {
            const item = self.first();
            self.head = (self.head + 1) % self.data.len;
            self.len -= 1;
            return item;
        }
    };
}
