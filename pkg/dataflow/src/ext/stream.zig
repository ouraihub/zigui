//! Stream and heterogeneous choice extensions.
const std = @import("std");
const c = @import("../contracts/types.zig");
const Source = @import("../runtime/links.zig").Source;

const Io = std.Io;

/// A lazy, single-pass view over a source. Each view is independent, but all
/// views consume from the same underlying source in the normal FIFO manner.
pub fn ReceiveAll(comptime T: type) type {
    return struct {
        const Self = @This();
        source: *Source(T),
        retained_version: ?u64 = null,

        /// Receive one item. A normally completed source is the end of the
        /// sequence; cancellation and other failures remain errors.
        pub fn next(self: *Self, io: Io) c.SendError!?T {
            return self.read(io, null, .none) catch |err| switch (err) {
                error.Closed => null,
                error.Timeout => unreachable,
                error.Canceled => return error.Canceled,
            };
        }

        /// Receive one item with cooperative cancellation and a deadline.
        pub fn nextWithToken(
            self: *Self,
            token: *const c.Token,
            timeout: Io.Timeout,
        ) (c.SendError || error{ Timeout, DifferentGraph })!?T {
            if (token.graph != self.source.node.graph) return error.DifferentGraph;
            return self.read(self.source.node.graph.io, token, timeout) catch |err| switch (err) {
                error.Closed => null,
                else => return err,
            };
        }

        /// Receive one item, bounded by a deadline.
        pub fn nextTimeout(
            self: *Self,
            io: Io,
            timeout: Io.Timeout,
        ) (c.SendError || error{Timeout})!?T {
            return self.read(io, null, timeout) catch |err| switch (err) {
                error.Closed => null,
                else => return err,
            };
        }

        fn read(
            self: *Self,
            io: Io,
            token: ?*const c.Token,
            timeout: Io.Timeout,
        ) (c.SendError || error{Timeout})!T {
            const graph = self.source.node.graph;
            const deadline = timeout.toDeadline(io);
            try graph.mutex.lock(io);
            defer graph.unlock();
            while (true) {
                try io.checkCancel();
                if (token) |tok| try tok.check();
                if (!self.source.retain or self.retained_version == null or
                    self.retained_version.? != self.source.version)
                {
                    if (self.source.available()) {
                        const value = self.source.readLocked();
                        if (self.source.retain) self.retained_version = self.source.version;
                        return value;
                    }
                } else if (self.source.node.completion.finished()) return error.Closed;
                if (self.source.node.aborting() or
                    (self.source.node.completion.finished() and !self.source.available())) return error.Closed;
                try graph.changed.waitTimeout(io, &graph.mutex, deadline);
            }
        }
    };
}

/// Construct a lazy stream view. No item is prefetched.
pub fn receiveAll(comptime T: type, source: *Source(T)) ReceiveAll(T) {
    return .{ .source = source };
}

/// Tagged result for a two-way heterogeneous choice.
pub fn Choice2(comptime A: type, comptime B: type) type {
    return union(enum) {
        first: A,
        second: B,
    };
}

/// Tagged result for a three-way heterogeneous choice.
pub fn Choice3(comptime A: type, comptime B: type, comptime C: type) type {
    return union(enum) {
        first: A,
        second: B,
        third: C,
    };
}

/// Atomically consume the first available source. Source order breaks ties.
pub fn choose2(
    io: Io,
    first: anytype,
    second: anytype,
) (c.SendError || error{DifferentGraph})!Choice2(
    @typeInfo(@TypeOf(first)).pointer.child.Item,
    @typeInfo(@TypeOf(second)).pointer.child.Item,
) {
    const graph = first.node.graph;
    if (second.node.graph != graph) return error.DifferentGraph;
    try graph.mutex.lock(io);
    defer graph.unlock();
    while (true) {
        try io.checkCancel();
        if (first.available()) return .{ .first = first.readLocked() };
        if (second.available()) return .{ .second = second.readLocked() };
        if ((first.node.aborting() or first.node.completion.finished()) and
            (second.node.aborting() or second.node.completion.finished())) return error.Closed;
        try graph.changed.wait(io, &graph.mutex);
    }
}

/// Atomically consume the first available source. Source order breaks ties.
pub fn choose3(
    io: Io,
    first: anytype,
    second: anytype,
    third: anytype,
) (c.SendError || error{DifferentGraph})!Choice3(
    @typeInfo(@TypeOf(first)).pointer.child.Item,
    @typeInfo(@TypeOf(second)).pointer.child.Item,
    @typeInfo(@TypeOf(third)).pointer.child.Item,
) {
    const graph = first.node.graph;
    if (second.node.graph != graph or third.node.graph != graph) return error.DifferentGraph;
    try graph.mutex.lock(io);
    defer graph.unlock();
    while (true) {
        try io.checkCancel();
        if (first.available()) return .{ .first = first.readLocked() };
        if (second.available()) return .{ .second = second.readLocked() };
        if (third.available()) return .{ .third = third.readLocked() };
        if ((first.node.aborting() or first.node.completion.finished()) and
            (second.node.aborting() or second.node.completion.finished()) and
            (third.node.aborting() or third.node.completion.finished())) return error.Closed;
        try graph.changed.wait(io, &graph.mutex);
    }
}
