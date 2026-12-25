const std = @import("std");
const df = @import("zigui_dataflow");
const t = std.testing;
const io = t.io;
const Buffer = df.BufferBlock(i32);
const Broadcast = df.BroadcastBlock(i32);
const limit: std.Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } };

// DIFF: graph teardown and the leak-checking allocator replace a forced GC.
test "DataflowBlockExtensionsTests.TestAsObservableAndAsObserver_AsObservableDoesntLeak" {
    for (0..1000) |_| {
        var g = df.Graph.init(t.allocator, io);
        defer g.deinit();
        const b = try Buffer.init(&g, .{});
        const adapter = try b.output.asObservable();
        try t.expect(adapter == try b.output.asObservable());
        try b.input.post(3);
        try t.expectEqual(3, b.output.tryReceive().?);
    }
}
test "DataflowBlockExtensionsTests.TestAsObservableAndAsObserver_BroadcastFaultyTarget" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const src = try Buffer.init(&g, .{});
    const a = try Buffer.init(&g, .{});
    const b = try Buffer.init(&g, .{});
    const adapter = try src.output.asObservable();
    _ = try adapter.subscribeTo(&a.input);
    const failing = try df.CustomTarget(i32).init(&g, struct {
        fn fail(_: *anyopaque, _: i32) !void {
            return error.ObserverFailed;
        }
    }.fail, &g);
    _ = try adapter.subscribeTo(&failing.input);
    _ = try adapter.subscribeTo(&b.input);
    try src.input.post(1);
    try t.expectError(error.Faulted, failing.node.completion.waitTimeout(io, limit));
    for ([_]*Buffer{ a, b }) |peer| {
        try t.expectError(error.Faulted, peer.node.completion.waitTimeout(io, limit));
        try t.expectEqual(error.ObserverFailed, peer.node.completion.cause().?);
    }
}
test "DataflowBlockExtensionsTests.TestAsObservableAndAsObserver_MixedTargets" {
    var observed: i32 = 0;
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const src = try Buffer.init(&g, .{});
    const adapter = try src.output.asObservable();
    const dest = try adapter.subscribe(struct {
        fn observe(ctx: *anyopaque, _: *const df.Token, v: i32) !void {
            const slot: *i32 = @ptrCast(@alignCast(ctx));
            slot.* = v;
        }
    }.observe, &observed);
    try src.input.post(42);
    src.node.complete();
    try dest.completion().waitTimeout(io, limit);
    try t.expectEqual(42, observed);
}
test "DataflowBlockExtensionsTests.TestAsObservableAndAsObserver_DataPropagation" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    for ([_]bool{ true, false }) |early| {
        const src = try Buffer.init(&g, .{});
        const dest = try Buffer.init(&g, .{});
        if (early) {
            try src.input.post(0);
            try src.input.post(1);
            src.node.complete();
        }
        _ = try (try src.output.asObservable()).subscribeTo(&dest.input);
        if (!early) {
            try src.input.post(-2);
            try src.input.post(-1);
            src.node.complete();
        }
        const base: i32 = if (early) 0 else -2;
        try t.expectEqual(base, dest.output.tryReceive().?);
        try t.expectEqual(base + 1, dest.output.tryReceive().?);
        try dest.node.completion.waitTimeout(io, limit);
    }
    const a = try Buffer.init(&g, .{});
    const b = try Buffer.init(&g, .{});
    const subscription = try (try a.output.asObservable()).subscribeTo(&b.input);
    try a.input.post(1);
    subscription.unsubscribe();
    try a.input.post(2);
    a.node.complete();
    try t.expectEqual(1, b.output.tryReceive().?);
    try t.expectEqual(2, a.output.tryReceive().?);
    try t.expect(b.node.active());
}
// DIFF: the original cause propagates, not a wrapped AggregateException.
test "DataflowBlockExtensionsTests.TestAsObservableAndAsObserver_ErrorPropagation" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    for ([_]bool{ true, false }) |before| {
        const src = try Buffer.init(&g, .{});
        if (before) src.node.fault(error.BadInput);
        var targets: [3]*Buffer = undefined;
        for (&targets) |*slot| {
            slot.* = try Buffer.init(&g, .{});
            _ = try (try src.output.asObservable()).subscribeTo(&slot.*.input);
        }
        if (!before) src.node.fault(error.BadInput);
        for (targets) |target| {
            try t.expectError(error.Faulted, target.node.completion.waitTimeout(io, limit));
            try t.expectEqual(error.BadInput, target.node.completion.cause().?);
        }
    }
}
test "DataflowBlockExtensionsTests.TestAsObservableAndAsObserver_AsObservableDoesntConsume" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try Buffer.init(&g, .{});
    try b.input.post(0);
    try b.input.post(1);
    _ = try b.output.asObservable();
    try t.expectEqual(2, b.node.metrics().queued);
    try t.expectEqual(0, b.output.tryReceive().?);
}
// DIFF: typed unlink is idempotent; no null-returning LinkTo delegate.
test "DataflowBlockExtensionsTests.TestAsObservableAndAsObserver_LinkAndUnlink" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try Buffer.init(&g, .{});
    const adapter = try b.output.asObservable();
    for (0..2) |i| {
        var subs: [5]*df.ReliableBroadcastBlock(i32).Subscriber = undefined;
        const dest = try Buffer.init(&g, .{});
        for (&subs) |*sub| sub.* = try adapter.subscribeTo(&dest.input);
        for (subs) |sub| sub.unsubscribe();
        for (subs) |sub| sub.unsubscribe();
        try b.input.post(@intCast(i));
        try t.expectEqual(0, dest.node.metrics().accepted);
        try t.expectEqual(@as(i32, @intCast(i)), b.output.tryReceive().?);
    }
}
test "DataflowBlockExtensionsTests.TestAsObservableAndAsObserver_ObservableIdempotency" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const src = try Buffer.init(&g, .{});
    const first = try src.output.asObservable();
    const second = try src.output.asObservable();
    try t.expectEqual(@intFromPtr(first), @intFromPtr(second));
}

test "callback subscription drains before completion" {
    var observed: i32 = 0;
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const src = try Buffer.init(&g, .{});
    const observable = try src.output.asObservable();
    const subscription = try observable.subscribe(struct {
        fn observe(ctx: *anyopaque, _: *const df.Token, value: i32) !void {
            const slot: *i32 = @ptrCast(@alignCast(ctx));
            slot.* += value;
        }
    }.observe, &observed);
    try src.input.post(2);
    try src.input.post(3);
    src.node.complete();
    try subscription.completion().waitTimeout(io, limit);
    try t.expectEqual(5, observed);
}

test "late subscribers can read a completed retained value" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const b = try Broadcast.init(&g, .{});
    try b.input.post(42);
    b.node.complete();
    const sub = try (try b.output.asObservable()).subscribeRaw();
    try t.expectEqual(42, sub.output.tryReceive().?);
    try sub.node.completion.waitTimeout(io, limit);
}

test "DataflowBlockExtensionsTests.TestAsObservableAndAsObserver_AllObserversGetData" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const Fan = df.ReliableBroadcastBlock(i32);
    const b = try Buffer.init(&g, .{});
    const adapter = try b.output.asObservable();
    var observers: [3]*Fan.Subscriber = undefined;
    for (&observers) |*slot| slot.* = try adapter.subscribeRaw();
    for (1..11) |v| try b.input.post(@intCast(v));
    b.node.complete();
    for (1..11) |v| for (observers) |dest| {
        try t.expectEqual(@as(i32, @intCast(v)), dest.output.tryReceive().?);
    };
    for (observers) |dest| try dest.node.completion.waitTimeout(io, limit);
    try b.node.completion.waitTimeout(io, limit);
}

test "DataflowBlockExtensionsTests.TestAsObservableAndAsObserver_BroadcastBackPressure" {
    var g = df.Graph.init(t.allocator, io);
    defer g.deinit();
    const src = try Buffer.init(&g, .{});
    const adapter = try src.output.asObservable();
    const slow = try Buffer.init(&g, .{ .capacity = 1 });
    const fast = try Buffer.init(&g, .{});
    _ = try adapter.subscribeTo(&slow.input);
    _ = try adapter.subscribeTo(&fast.input);
    for (1..4) |i| try src.input.post(@intCast(i));
    try t.expectEqual(1, fast.output.tryReceive().?);
    try t.expectEqual(2, fast.output.tryReceive().?);
    try t.expect(fast.output.tryReceive() == null);
    try t.expectEqual(1, src.node.metrics().queued);
    try t.expectEqual(1, slow.output.tryReceive().?);
    try t.expectEqual(3, fast.output.tryReceive().?);
    src.node.complete();
    try t.expectEqual(2, slow.output.tryReceive().?);
    try t.expectEqual(3, slow.output.tryReceive().?);
    try slow.node.completion.waitTimeout(io, limit);
    try fast.node.completion.waitTimeout(io, limit);
}
