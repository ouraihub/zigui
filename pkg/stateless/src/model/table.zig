const std = @import("std");
const api = @import("types.zig");

/// Indices remain valid across reallocations and moves of a static definition.
pub fn Table(comptime Item: type, comptime dynamic: bool, comptime capacity: usize) type {
    if (dynamic) return struct {
        allocator: std.mem.Allocator,
        list: std.ArrayList(Item) = .empty,

        pub fn deinit(self: *@This()) void {
            self.list.deinit(self.allocator);
        }

        pub fn items(self: *const @This()) []const Item {
            return self.list.items;
        }

        pub fn at(self: *@This(), index: usize) *Item {
            return &self.list.items[index];
        }

        pub fn append(self: *@This(), item: Item) api.ConfigError!void {
            try self.list.append(self.allocator, item);
        }
    };
    return struct {
        buffer: [capacity]Item = undefined,
        len: usize = 0,

        pub fn items(self: *const @This()) []const Item {
            return self.buffer[0..self.len];
        }

        pub fn at(self: *@This(), index: usize) *Item {
            return &self.buffer[0..self.len][index];
        }

        pub fn append(self: *@This(), item: Item) api.ConfigError!void {
            if (self.len == capacity) return error.TableFull;
            self.buffer[self.len] = item;
            self.len += 1;
        }
    };
}
