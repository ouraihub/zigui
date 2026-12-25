pub fn Queue(comptime Event: type, comptime capacity: usize) type {
    if (capacity == 0) return struct {};
    return struct {
        const Item = struct { event: Event, strict: bool };
        items: [capacity]Item = undefined,
        head: usize = 0,
        len: usize = 0,

        pub fn push(self: *@This(), event: Event, strict: bool) error{QueueFull}!void {
            if (self.len == capacity) return error.QueueFull;
            const tail = (self.head + self.len) % capacity;
            self.items[tail] = .{ .event = event, .strict = strict };
            self.len += 1;
        }

        // A callback may reuse the vacated slot, so take the item by value.
        pub fn pop(self: *@This()) ?Item {
            if (self.len == 0) return null;
            const item = self.items[self.head];
            self.head = (self.head + 1) % capacity;
            self.len -= 1;
            return item;
        }
    };
}
