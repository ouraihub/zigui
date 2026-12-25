//! .NET 8 TransformManyBlockTests: lifecycle and admission in both partial fixtures.
const std = @import("std");
const df = @import("zigui_dataflow");
const h = @import("harness.zig");
const t = std.testing;
const io = t.io;
const Buffer = df.BufferBlock(usize);

comptime {
    _ = @import("flow.zig");
    _ = @import("enumeration.zig");
    _ = @import("ordering.zig");
    _ = @import("scheduling.zig");
}

fn constructor(mode: h.Mode) !void {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try h.block(mode, &g, .{});
    try h.expectEmpty(b);
    try t.expect(!b.node.completion.finished());
    b.node.cancel();
    try t.expectError(error.Canceled, h.done(b));
    try h.expectEmpty(b);
}

test "TransformManyBlockTests.TestCtor" {
    for (h.delegates) |mode| try constructor(mode);
}

// DIFF: Async yields use Io futures; cancellation is requested after initialization.
test "TransformManyBlockTests.TestCtorAsyncEnumerable" {
    try constructor(.stream);
}

fn arguments(mode: h.Mode) !void {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    try t.expectError(error.InvalidOptions, h.block(mode, &g, .{ .capacity = 0 }));
    try t.expectError(error.InvalidOptions, h.block(mode, &g, .{ .max_concurrency = 0 }));
    const b = try h.block(mode, &g, .{});
    const target = try Buffer.init(&g, .{});
    try t.expectError(error.InvalidOptions, b.output.linkTo(&target.input, .{ .max_messages = 0 }));
    try b.input.post(1);
    try t.expectEqual(1, try h.receive(&b.output));
    try t.expect(target.output.tryReceive() == null);
}

// DIFF: Non-null pointers and typed handles replace null/header checks; test invalid options.
test "TransformManyBlockTests.TestArgumentExceptions" {
    for (h.delegates) |mode| try arguments(mode);
}

// DIFF: Invalid block/link options replace unrepresentable null delegates and headers.
test "TransformManyBlockTests.TestArgumentExceptionsAsyncEnumerable" {
    try arguments(.stream);
}

fn offer(mode: h.Mode) !void {
    for ([_]usize{ 16, 10 }) |capacity| {
        for (h.both) |linked| {
            var g = df.Graph.init(t.allocator, io);
            defer g.deinit();
            const b = try h.block(mode, &g, .{ .capacity = capacity });
            if (linked) {
                const source = try Buffer.init(&g, .{});
                for (1..4) |i| try source.input.post(i);
                try t.expectEqual(3, source.node.metrics().queued);
                _ = try source.output.linkTo(&b.input, .{});
                source.node.complete();
                try source.node.completion.waitTimeout(io, h.limit);
            } else {
                for (1..4) |i| try t.expectEqual(df.Offer.accepted, try b.input.offerMessage(.{ .id = @intCast(i) }, i, null, false));
            }
            b.node.complete();
            for (1..4) |i| try t.expectError(error.Closed, b.input.post(i));
            for (1..4) |i| try t.expectEqual(i, try h.receive(&b.output));
            try h.done(b);
        }
    }
}

test "TransformManyBlockTests.TestOfferMessage" {
    for (h.delegates) |mode| try offer(mode);
}

test "TransformManyBlockTests.TestOfferMessageAsyncEnumerable" {
    try offer(.stream);
}

fn post(mode: h.Mode) !void {
    for ([_]usize{ 1, 16 }) |capacity| {
        var g = df.Graph.init(t.allocator, io);
        defer g.deinit();
        const b = try h.block(mode, &g, .{ .capacity = capacity });
        try b.input.post(0);
        b.node.complete();
        try t.expectError(error.Closed, b.input.post(0));
        try t.expectEqual(0, try h.receive(&b.output));
        try h.done(b);
    }
}

// DIFF: Spare capacity stands in for unbounded admission.
test "TransformManyBlockTests.TestPost" {
    for (h.delegates) |mode| try post(mode);
}

// DIFF: A bounded stream uses one future per yield.
test "TransformManyBlockTests.TestPostAsyncEnumerable" {
    try post(.stream);
}

fn completion(mode: h.Mode) !void {
    for (h.both) |before| {
        var g = df.Graph.init(t.allocator, io);
        defer g.deinit();
        const b = try h.block(mode, &g, .{});
        if (before) try t.expect(!b.node.completion.finished());
        b.node.complete();
        try h.done(b);
        try h.done(b);
        try t.expectEqual(df.Status.completed, b.node.completion.status());
    }
}

test "TransformManyBlockTests.TestCompletionTask" {
    try completion(.direct);
}

// DIFF: Io-backed emitter replaces the IAsyncEnumerable delegate.
test "TransformManyBlockTests.TestCompletionTaskAsyncEnumerable" {
    try completion(.stream);
}

fn links(mode: h.Mode) !void {
    for (h.both) |append| {
        var g = df.Graph.init(t.allocator, io);
        defer g.deinit();
        const b = try h.block(mode, &g, .{});
        const first = try Buffer.init(&g, .{});
        const second = try Buffer.init(&g, .{});
        const opts = df.Source(usize).LinkOptions{ .max_messages = 1, .append = append };
        _ = try b.output.linkTo(&first.input, opts);
        _ = try b.output.linkTo(&second.input, opts);
        try b.input.post(1);
        try b.input.post(2);
        b.node.complete();
        try h.done(b);
        try t.expectEqual(@as(usize, if (append) 1 else 2), first.output.tryReceive());
        try t.expectEqual(@as(usize, if (append) 2 else 1), second.output.tryReceive());
    }
}

test "TransformManyBlockTests.TestLinkToOptions" {
    for (h.delegates) |mode| try links(mode);
}

// DIFF: Io-backed yields replace async iteration.
test "TransformManyBlockTests.TestLinkToOptionsAsyncEnumerable" {
    try links(.stream);
}

fn precanceled(mode: h.Mode) !void {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try h.block(mode, &g, .{ .initially_canceled = true });
    try t.expectError(error.Canceled, h.done(b));
    const sink = try df.NullTarget(usize).init(&g);
    const link = try b.output.linkTo(&sink.input, .{});
    link.unlink();
    try t.expectError(error.Closed, b.input.post(42));
    try t.expectError(error.Closed, b.input.sendTimeout(io, 42, h.limit));
    try h.expectEmpty(b);
    b.node.complete();
    try t.expectError(error.Canceled, h.done(b));
}

test "TransformManyBlockTests.TestPrecanceled" {
    try precanceled(.direct);
}

test "TransformManyBlockTests.TestPrecanceledAsyncEnumerable" {
    try precanceled(.stream);
}

fn abort(mode: h.Mode, drain_first: bool) !void {
    for (h.both) |fault| {
        var g = df.Graph.init(t.allocator, io);
        defer g.deinit();
        const b = try h.block(mode, &g, .{});
        if (drain_first) {
            for (0..4) |i| try b.input.post(i);
            for (0..2) |i| try t.expectEqual(i, try h.receive(&b.output));
        } else try b.input.post(1);
        if (fault) {
            const cause = if (drain_first) error.InvalidCast else error.InvalidOperation;
            b.node.fault(cause);
            try t.expectError(error.Faulted, h.done(b));
            try t.expectEqual(cause, b.node.completion.cause().?);
        } else {
            b.node.cancel();
            try t.expectError(error.Canceled, h.done(b));
        }
        try h.expectEmpty(b);
        try t.expectEqual(0, b.node.metrics().running);
    }
}

test "TransformManyBlockTests.TestCountZeroAtCompletion" {
    try abort(.direct, false);
}

// DIFF: Per-yield futures model the stream and tryReceive checks output emptiness.
test "TransformManyBlockTests.TestCountZeroAtCompletionAsyncEnumerable" {
    try abort(.stream, false);
}

// DIFF: Zig fault requires a non-null error; use node cancellation rather than a token source.
test "TransformManyBlockTests.TestFaultingAndCancellation" {
    try abort(.direct, true);
}

// DIFF: No null fault; node cancellation aborts an Io-backed stream.
test "TransformManyBlockTests.TestFaultingAndCancellationAsyncEnumerable" {
    try abort(.stream, true);
}
