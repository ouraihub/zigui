const std = @import("std");
const api = @import("types.zig");

pub const Phase = enum { transitioned, completed };

/// Separate from state actions: transition subscriptions are mutable per machine.
pub fn Callbacks(comptime M: type, comptime capacity: usize) type {
    return struct {
        const Self = @This();
        const Slot = struct { phase: Phase, action: M.Operation };
        entries: [capacity]Slot = undefined,
        len: usize = 0,

        pub fn register(self: *Self, phase: Phase, action: M.Operation) error{TableFull}!void {
            self.unregister(phase, action);
            if (self.len == capacity) return error.TableFull;
            self.entries[self.len] = .{ .phase = phase, .action = action };
            self.len += 1;
        }

        pub fn unregister(self: *Self, phase: Phase, action: M.Operation) void {
            for (self.entries[0..self.len], 0..) |entry, i| {
                if (entry.phase != phase or !std.meta.eql(entry.action, action)) continue;
                self.len -= 1;
                const rest = self.entries[i + 1 ..][0 .. self.len - i];
                std.mem.copyForwards(Slot, self.entries[i..self.len], rest);
                return;
            }
        }

        pub fn unregisterAll(self: *Self) void {
            self.len = 0;
        }

        pub fn notify(
            self: *const Self,
            machine: *M,
            phase: Phase,
            change: *const M.Transition,
            io: ?std.Io,
        ) api.FireError!void {
            // Invoke() rejects the entire multicast group before any subscriber can run.
            if (io == null) {
                for (self.entries[0..self.len]) |entry| {
                    if (entry.phase == phase and entry.action == .task) return error.AsyncRequired;
                }
            }
            // Stateless invokes the synchronous delegate first, then awaits each async subscriber.
            for (self.entries[0..self.len]) |entry| {
                if (entry.phase == phase and entry.action == .sync)
                    entry.action.sync(machine.context, change);
            }
            for (self.entries[0..self.len]) |entry| {
                if (entry.phase == phase and entry.action == .task)
                    try machine.invoke(entry.action, change, io);
            }
        }
    };
}
