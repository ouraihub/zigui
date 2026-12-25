const std = @import("std");
const df = @import("zigui_dataflow");
const t = std.testing;
const io = t.io;
const H = df.MessageHeader;
const Send = df.SendOffer(i32);
const R = df.Receiver(i32);
const limit: std.Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(3) } };

const Endpoint = struct {
    mode: enum { fail, invalid, release, cancel, cancel_before },
    offers: usize = 0,
    received: ?i32 = null,
    fn offer(ctx: *anyopaque, h: H, value: i32, source: ?*Send, required: bool) !df.Offer {
        const s: *@This() = @ptrCast(@alignCast(ctx));
        try t.expectEqual(42, value);
        try t.expect(h.valid());
        const src = source orelse return .declined;
        try t.expect(required);
        s.offers += 1;
        switch (s.mode) {
            .fail => return error.Format,
            .invalid => {
                try t.expectError(error.InvalidHeader, src.consume(.{}));
                try t.expectError(error.InvalidHeader, src.reserve(.{ .id = -3 }));
                try t.expectError(error.NotReserved, src.release(h));
            },
            .cancel_before => {
                src.cancel();
                try t.expect(try src.consume(h) == null);
                return .postponed;
            },
            .release, .cancel => if (s.offers == 1) {
                try t.expect(try src.reserve(h));
                try t.expect(!try src.reserve(h));
                if (s.mode == .cancel) src.cancel();
                try src.release(h);
                return .postponed;
            },
        }
        s.received = try src.consume(h);
        try t.expect(try src.consume(h) == null);
        return .accepted;
    }
    fn send(self: *@This()) !bool {
        var s = Send.init(io, 42);
        return s.send(.{ .context = self, .offer = offer }, limit);
    }
};
test "DataflowBlockExtensionsTests.TestSendAsync_FaultyTarget" {
    var ep = Endpoint{ .mode = .fail };
    try t.expectError(error.Format, ep.send());
    try t.expect(ep.received == null);
}
test "DataflowBlockExtensionsTests.TestSendAsync_BehavesAsGoodSource" {
    var ep = Endpoint{ .mode = .invalid };
    try t.expect(try ep.send());
    try t.expectEqual(42, ep.received.?);
}
test "DataflowBlockExtensionsTests.TestSendAsync_ReserveRelease" {
    var ep = Endpoint{ .mode = .release };
    try t.expect(try ep.send());
    try t.expectEqual(2, ep.offers);
    try t.expectEqual(42, ep.received.?);
    ep = .{ .mode = .cancel };
    try t.expectError(error.Canceled, ep.send());
    try t.expectEqual(1, ep.offers);
    try t.expect(ep.received == null);
}
test "DataflowBlockExtensionsTests.TestSendAsync_ConsumeCanceled" {
    var ep = Endpoint{ .mode = .cancel_before };
    try t.expectError(error.Canceled, ep.send());
    try t.expect(ep.received == null);
}

const Input = struct {
    mode: enum { fail_read, fail_link, fail_consume, ready, empty },
    detached: usize = 0,
    fn from(raw: *anyopaque) *@This() {
        return @ptrCast(@alignCast(raw));
    }
    fn get(raw: *anyopaque) !?i32 {
        if (from(raw).mode == .fail_read) return error.BadSource;
        return null;
    }
    fn detach(raw: *anyopaque) void {
        from(raw).detached += 1;
    }
    fn consume(_: *anyopaque, _: H) !?i32 {
        return error.Format;
    }
    fn reserve(_: *anyopaque, _: H) !bool {
        return false;
    }
    fn release(_: *anyopaque, _: H) !void {
        return error.NotReserved;
    }
    fn link(raw: *anyopaque, target: *R) !R.Link {
        const s = from(raw);
        const h: H = .{ .id = 22 };
        switch (s.mode) {
            .fail_read => return error.UnexpectedRegistration,
            .fail_link => return error.InvalidCast,
            .fail_consume => try t.expectEqual(df.Offer.permanently_declined, try target.offerMessage(h, 1, .{ .context = s, .reserve = reserve, .consume = consume, .release = release }, true)),
            .ready => {
                try t.expectError(error.InvalidHeader, target.offerMessage(.{}, 1, null, false));
                try t.expectError(error.MissingSource, target.offerMessage(h, 1, null, true));
                try t.expectEqual(df.Offer.accepted, try target.offerMessage(h, 42, null, false));
                try t.expectEqual(df.Offer.permanently_declined, try target.offerMessage(h, 43, null, false));
            },
            .empty => target.finish(),
        }
        return .{ .context = s, .detach = detach };
    }
    fn src(s: *@This()) R.Source {
        return .{ .context = s, .try_receive = get, .link = link };
    }
};
test "DataflowBlockExtensionsTests.TestReceive_WellBehavingTarget" {
    var s = Input{ .mode = .ready };
    try t.expectEqual(42, try R.receive(io, s.src(), limit));
    try t.expectEqual(1, s.detached);
}
test "DataflowBlockExtensionsTests.TestReceive_FaultySourceConsume" {
    var s = Input{ .mode = .fail_consume };
    try t.expectError(error.Format, R.receive(io, s.src(), limit));
    try t.expectEqual(1, s.detached);
}
test "DataflowBlockExtensionsTests.TestReceive_FaultySourceTryReceive" {
    var s = Input{ .mode = .fail_read };
    try t.expectError(error.BadSource, R.receive(io, s.src(), limit));
    try t.expectEqual(0, s.detached);
}
test "DataflowBlockExtensionsTests.TestOutputAvailableAsync_FaultySource" {
    var s = Input{ .mode = .fail_link };
    try t.expectError(error.InvalidCast, R.outputAvailable(io, s.src(), limit));
}
test "DataflowBlockExtensionsTests.TestChoose_WellBehavingTarget" {
    var first = Input{ .mode = .empty };
    var last = Input{ .mode = .ready };
    const selection = try R.choose(io, &.{ first.src(), last.src() }, limit);
    try t.expectEqual(1, selection.index);
    try t.expectEqual(42, selection.value);
    try t.expectEqual(1, first.detached);
    try t.expectEqual(1, last.detached);
}
test "DataflowBlockExtensionsTests.TestChoose_FaultySource" {
    var s = Input{ .mode = .fail_read };
    try t.expectError(error.BadSource, R.choose(io, &.{ s.src(), s.src() }, limit));
    s.mode = .empty;
    var bad = Input{ .mode = .fail_link };
    try t.expectError(error.InvalidCast, R.choose(io, &.{ s.src(), bad.src() }, limit));
    try t.expectEqual(1, s.detached);
}
