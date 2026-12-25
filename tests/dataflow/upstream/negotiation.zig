//! Ported from the .NET 8 delegate-based source fixtures. Native participants
//! must remain untouched if a third party cannot honor a group reservation.
const df = @import("zigui_dataflow");
const t = @import("std").testing;
const H = df.MessageHeader;
const B = df.BufferBlock(i32);
const Batch = df.BatchBlock(i32, 2);
const Join = df.JoinBlock(i32, i32);
const limit: @import("std").Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(3) } };
const External = struct {
    failure: enum { none, reserve, consume, release, missing, unavailable } = .none,
    reserved: usize = 0,
    consumed: usize = 0,
    released: usize = 0,
    fn from(ctx: *anyopaque) *@This() {
        return @ptrCast(@alignCast(ctx));
    }
    fn reserve(ctx: *anyopaque, header: H) !bool {
        if (header.id != 2) return error.BadHeader;
        const s = from(ctx);
        s.reserved += 1;
        if (s.failure == .reserve) return error.InvalidCast;
        return s.failure != .unavailable;
    }
    fn consume(ctx: *anyopaque, header: H) !?i32 {
        if (header.id != 2) return error.BadHeader;
        const s = from(ctx);
        s.consumed += 1;
        return switch (s.failure) {
            .consume => error.Format,
            .missing => null,
            else => 42,
        };
    }
    fn release(ctx: *anyopaque, _: H) !void {
        const s = from(ctx);
        s.released += 1;
        if (s.failure == .release) return error.Format;
    }
    fn source(self: *@This()) df.MessageSource(i32) {
        return .{ .context = self, .reserve = reserve, .consume = consume, .release = release };
    }
    fn offer(self: *@This(), port: *df.Target(i32)) !void {
        try t.expectEqual(df.Offer.postponed, try port.offerMessage(.{ .id = 2 }, -1, self.source(), true));
    }
};
fn fault(n: *df.Node, cause: anyerror) !void {
    try t.expectError(error.Faulted, n.completion.waitTimeout(t.io, limit));
    try t.expectEqual(cause, n.completion.cause().?);
}

test "DataflowBlockExtensionsTests.TestDataflowMessageHeader" {
    try t.expectError(error.InvalidHeader, H.init(0));
    try t.expect(!(H{}).valid());
    try t.expect((try H.init(-1)).valid());
    try t.expectEqual(42, (try H.init(42)).id);
    try t.expectEqual(try H.init(1), try H.init(1));
    try t.expect((try H.init(1)).id != (try H.init(2)).id);
}

test "BufferBlockTests.TestFaultySource" {
    var s: External = .{ .failure = .consume };
    var g = df.Graph.init(t.allocator, t.io);
    defer g.deinit();
    const b = try B.init(&g, .{ .capacity = 1 });
    try b.input.post(1);
    try s.offer(&b.input);
    try t.expectEqual(0, s.consumed);
    try t.expectEqual(1, b.output.tryReceive().?);
    try fault(&b.node, error.Format);
    try t.expectEqual(1, s.consumed);
}

test "BufferBlockTests.TestReleasingFailsAtCompletion" {
    var s: External = .{ .failure = .release };
    var g = df.Graph.init(t.allocator, t.io);
    defer g.deinit();
    const b = try B.init(&g, .{ .capacity = 1 });
    try b.input.post(1);
    try t.expectEqual(df.Offer.postponed, try b.input.offerMessage(.{ .id = 2 }, 1, s.source(), false));
    b.node.complete();
    try fault(&b.node, error.Format);
    try t.expectEqual(1, s.released);
    try t.expectEqual(0, s.consumed);
}

fn badBatch(s: *External, cause: anyerror) !void {
    for ([_]bool{ true, false }) |early| {
        var g = df.Graph.init(t.allocator, t.io);
        defer g.deinit();
        const buf = try B.init(&g, .{});
        const b = try Batch.init(&g, .{ .greedy = false });
        try buf.input.post(1);
        if (early) _ = try buf.output.linkTo(&b.input, .{});
        try s.offer(&b.input);
        if (!early) _ = try buf.output.linkTo(&b.input, .{});
        try fault(&b.node, cause);
        try t.expectEqual(1, buf.output.tryReceive().?);
        try t.expect(b.output.tryReceive() == null);
    }
}
test "BatchBlockTests.TestNonGreedyFailedConsume" {
    var bad: External = .{ .failure = .consume };
    try badBatch(&bad, error.Format);
    bad = .{ .failure = .missing };
    try badBatch(&bad, error.ReservationLost);
}
test "BatchBlockTests.TestReleaseOnReserveException" {
    var bad: External = .{ .failure = .reserve };
    try badBatch(&bad, error.InvalidCast);
    try t.expectEqual(0, bad.consumed);
}

test "JoinBlockTests.TestNonGreedyFailToConsumeReservedMessage" {
    var a: External = .{ .failure = .missing };
    var b: External = .{};
    var g = df.Graph.init(t.allocator, t.io);
    defer g.deinit();
    const j = try Join.init(&g, .{ .greedy = false });
    try a.offer(&j.inputs[0]);
    try b.offer(&j.inputs[1]);
    try fault(&j.node, error.ReservationLost);
    try t.expectEqual(0, b.consumed);
    try t.expectEqual(1, b.released);
}
test "JoinBlockTests.TestNonGreedyReleasingFailsAtCompletion" {
    var a: External = .{ .failure = .release };
    var g = df.Graph.init(t.allocator, t.io);
    defer g.deinit();
    const j = try Join.init(&g, .{ .greedy = false });
    try a.offer(&j.inputs[0]);
    j.node.complete();
    try fault(&j.node, error.Format);
    try t.expectEqual(1, a.released);
}
test "JoinBlockTests.TestNonGreedyConsumingFailsWhileJoining" {
    var a: External = .{ .failure = .consume };
    var g = df.Graph.init(t.allocator, t.io);
    defer g.deinit();
    const j = try Join.init(&g, .{ .greedy = false });
    const b = try B.init(&g, .{});
    try a.offer(&j.inputs[0]);
    try b.input.post(2);
    _ = try b.output.linkTo(&j.inputs[1], .{});
    try fault(&j.node, error.Format);
    try t.expectEqual(2, b.output.tryReceive().?);
}
test "a temporary missing source releases peers; duplicate postponement commits once" {
    var a: External = .{};
    var b: External = .{ .failure = .unavailable };
    var g = df.Graph.init(t.allocator, t.io);
    defer g.deinit();
    const j = try Join.init(&g, .{ .greedy = false });
    try a.offer(&j.inputs[0]);
    try a.offer(&j.inputs[0]);
    try b.offer(&j.inputs[1]);
    try t.expectEqual(1, a.released);
    try t.expectEqual(0, a.consumed);
    try t.expect(j.node.active());
    b.failure = .none;
    try a.offer(&j.inputs[0]);
    try b.offer(&j.inputs[1]);
    const pair = j.output.tryReceive().?;
    try t.expectEqual(42, pair[0]);
    try t.expectEqual(42, pair[1]);
    try t.expectEqual(1, a.consumed);
    try t.expectEqual(1, b.consumed);
}

test "a full custom endpoint resumes without prematurely consuming its external offer" {
    const Sink = struct {
        ready: bool = false,
        last: i32 = 0,
        fn space(ctx: *anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.ready;
        }
        fn accept(ctx: *anyopaque, value: i32) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.last = value;
        }
    };
    var dst: Sink = .{};
    var src: External = .{};
    var g = df.Graph.init(t.allocator, t.io);
    defer g.deinit();
    const target = try df.CustomTarget(i32).initWithReady(&g, Sink.accept, &dst, Sink.space);
    try src.offer(&target.input);
    try t.expectEqual(0, src.consumed);
    dst.ready = true;
    target.notifyReady();
    try t.expectEqual(42, dst.last);
    try t.expectEqual(1, src.consumed);
    src.failure = .missing;
    try t.expectEqual(df.Offer.not_available, try target.input.offerMessage(.{ .id = 2 }, 1, src.source(), true));
    try t.expectEqual(1, target.node.metrics().accepted);
}
