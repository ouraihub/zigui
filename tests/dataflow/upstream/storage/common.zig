const std = @import("std");
const df = @import("zigui_dataflow");
const t = std.testing;
const io = t.io;
const Buffer = df.BufferBlock(i32);
pub const limit: std.Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } };
pub const flags = [_]bool{ false, true };

pub fn identity(x: i32) i32 {
    return x;
}

pub fn twice(x: i32) i32 {
    return 2 * x;
}

pub fn arguments(comptime Block: type) !void {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    var other = df.Graph.init(t.allocator, io);
    defer other.deinit();
    try t.expectError(error.InvalidOptions, Block.init(&g, .{ .capacity = 0 }));
    const block = try Block.init(&g, .{});
    try t.expectError(error.InvalidHeader, block.input.offerMessage(.{}, 10, null, false));
    try t.expectError(error.MissingSource, block.input.offerMessage(.{ .id = 1 }, 10, null, true));
    const local = try Buffer.init(&g, .{});
    const foreign = try Buffer.init(&other, .{});
    try t.expectError(error.InvalidOptions, block.output.linkTo(&local.input, .{ .max_messages = 0 }));
    try t.expectError(error.DifferentGraph, block.output.linkTo(&foreign.input, .{}));
    try block.input.post(42);
    try t.expectEqual(42, block.output.tryReceive().?);
    try t.expect(local.output.tryReceive() == null and foreign.output.tryReceive() == null);
}

pub fn completion(comptime Block: type) !void {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    for (flags) |before| {
        const block = try Block.init(&g, .{});
        const earlier = if (before) &block.node.completion else null;
        if (earlier) |done| try t.expect(!done.finished());
        block.node.complete();
        const done = &block.node.completion;
        if (earlier) |previous| try t.expectEqual(previous, done);
        try done.waitTimeout(io, limit);
        try t.expectEqual(df.Status.completed, done.status());
        try done.waitTimeout(io, limit);
    }
}

fn offer(input: *df.Target(i32), value: i32) df.Offer {
    const g = input.node.graph;
    g.lock();
    defer g.unlock();
    const result = input.offerLocked(value);
    g.pump();
    return result;
}

pub fn offerMessage(comptime Block: type) !void {
    const once = Block == df.WriteOnceBlock(i32);
    const count = if (once) 1 else 3;
    for ([_]df.Options{ .{}, .{ .capacity = 10 } }) |options| {
        var g = df.Graph.init(t.allocator, io);
        defer g.deinit();
        for (flags) |linked| {
            const target = try Block.initClone(&g, options, if (once) identity else null);
            if (linked) {
                const source = try Buffer.init(&g, .{});
                for (1..count + 1) |i| try source.input.post(@intCast(i));
                try t.expectEqual(count, source.node.metrics().queued);
                _ = try source.output.linkTo(&target.input, .{});
                source.node.complete();
                try source.node.completion.waitTimeout(io, limit);
            } else {
                for (1..count + 1) |i| try t.expectEqual(df.Offer.accepted, offer(&target.input, @intCast(i)));
                if (once) try t.expectEqual(df.Offer.permanently_declined, offer(&target.input, 1));
            }
            for (1..count + 1) |i| try t.expectEqual(@as(i32, @intCast(i)), target.output.tryReceive().?);
            target.node.complete();
            for (0..3) |_| try t.expectEqual(df.Offer.permanently_declined, offer(&target.input, 0));
            try target.node.completion.waitTimeout(io, limit);
        }
    }
}

pub fn cancellation(comptime Block: type) !void {
    var stopped = df.Graph.init(t.allocator, io);
    defer stopped.deinit();
    stopped.cancel();
    try t.expectError(error.Closed, Block.init(&stopped, .{}));

    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const block = try Block.init(&g, .{ .initially_canceled = true });
    const sink = try df.NullTarget(i32).init(&g);
    const link = try block.output.linkTo(&sink.input, .{});
    link.unlink();
    try t.expectError(error.Closed, block.input.post(42));
    try t.expectError(error.Closed, block.input.sendTimeout(io, 43, limit));
    try t.expectEqual(0, block.node.metrics().queued);
    try t.expect(block.output.tryReceive() == null);
    try t.expectError(error.Closed, block.output.receive(io));
    block.node.complete();
    try t.expectError(error.Canceled, block.node.completion.waitTimeout(io, limit));
    try t.expectError(error.Canceled, block.node.token.check());
}

pub fn abort(node: *df.Node, fault: bool) !void {
    if (fault) {
        node.fault(error.InvalidCast);
        try t.expectError(error.Faulted, node.completion.waitTimeout(io, limit));
        try t.expectEqual(error.InvalidCast, node.completion.cause().?);
    } else {
        node.cancel();
        try t.expectError(error.Canceled, node.completion.waitTimeout(io, limit));
        try t.expectError(error.Canceled, node.token.check());
    }
}

pub fn faultyScheduler(comptime Block: type) !void {
    const Scheduler = struct {
        fn fail(ctx: *anyopaque, _: *const fn (*anyopaque) void, _: *anyopaque) df.InitError!std.Thread {
            const requested: *bool = @ptrCast(ctx);
            requested.* = true;
            return error.ConcurrencyUnavailable;
        }
    };
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    var requested = false;
    try t.expectError(error.InvalidOptions, Block.init(&g, .{
        .capacity = 1,
        .scheduler = .{ .context = &requested, .spawn = Scheduler.fail },
    }));
    try t.expect(!requested);
}

pub fn matches(comptime expected: i32) *const fn (i32) bool {
    return struct {
        fn equal(value: i32) bool {
            return expected == value;
        }
    }.equal;
}

pub fn filtered(source: *df.Source(i32), dest: *Buffer, comptime value: i32, accept: bool) !void {
    const link = try source.linkTo(&dest.input, .{ .filter = matches(value), .max_messages = 1 });
    defer link.unlink();
    const result = dest.output.tryReceive();
    if (accept) try t.expectEqual(value, result.?) else try t.expect(result == null);
}

// Bound the receive even if an expected wakeup never comes.
pub fn receiveThenPost(comptime T: type, block: anytype, value: T, wait_for_reader: bool) !void {
    const Reader = struct {
        entered: std.Io.Event = .unset,
        done: std.Io.Event = .unset,
        fn run(self: *@This(), source: *df.Source(T)) df.SendError!T {
            self.entered.set(io);
            defer self.done.set(io);
            return source.receive(io);
        }
    };
    var reader: Reader = .{};
    var future = try io.concurrent(Reader.run, .{ &reader, &block.output });
    defer _ = future.cancel(io) catch {};
    if (wait_for_reader) {
        try reader.entered.waitTimeout(io, limit);
        try t.expect(!reader.done.isSet());
        try t.expect(block.output.tryReceive() == null);
    }
    try block.input.post(value);
    try reader.done.waitTimeout(io, limit);
    try t.expectEqual(value, try future.await(io));
}
