//! Request and startup trace lifetime, privacy and correlation tests.
const std = @import("std");
const base = @import("zigui_base");
const rpc = @import("../protocol/protocol.zig");
const tracing = @import("tracing.zig");
const Io = std.Io;
const Writer = @import("request.zig").Writer;

/// Exercise terminal records across success, server errors, replacement and startup failure.
pub fn traceTerminals(
    comptime Session: type,
    comptime receive: anytype,
    comptime fail: anytype,
) !void {
    const t = std.testing;
    const io = t.io;
    var sink: base.MemorySink = .init(t.allocator, io);
    defer sink.deinit();
    var session: Session = .{
        .gpa = t.allocator,
        .exchange = .{ .io = io, .queue = .{ .generation = 1 } },
        .waker = undefined,
        .launch = undefined,
        .trace_config = .{
            .logger = .init(sink.sink(), base.log.ioClock(&io), .debug),
            .clock = base.log.ioMonotonicClock(&io),
        },
    };
    defer session.exchange.deinit();
    const path = "file:///private-source.zig";
    var scratch: [512]u8 = undefined;
    var output: [2048]u8 = undefined;
    var writer: Io.Writer = .fixed(&output);
    const tx: Writer = .{ .pipe = &writer, .scratch = &scratch };
    var parsed: std.heap.ArenaAllocator = .init(t.allocator);
    defer parsed.deinit();
    const a = parsed.allocator();
    const success = try rpc.envelope(
        \\{"jsonrpc":"2.0","id":3,"result":{"uri":"file:///private-source.zig",
        \\"range":{"start":{"line":14,"character":16},"end":{"line":14,"character":16}}}}
    , a);
    const canceled = try rpc.envelope(
        \\{"jsonrpc":"2.0","id":4,"error":{"code":-32800,"message":"private-server-message"}}
    , a);
    const rejected = try rpc.envelope(
        \\{"jsonrpc":"2.0","id":5,"error":{"code":-32601,"message":"private-server-message"}}
    , a);
    for ([_]rpc.Value{ success, canceled, rejected }) |response| {
        try session.definition(1, .{ .line = 10, .character = 20 });
        try session.exchange.sendRequest(tx, path, session.exchange.nextAction().request);
        try t.expect(try receive(&session, response));
        try t.expect(!try receive(&session, response));
    }
    // Superseded in the queue, then a failure of the session before the replacement can send.
    try session.definition(1, .{ .line = 0, .character = 0 });
    try session.definition(1, .{ .line = 0, .character = 0 });
    session.startup = session.trace_config.start(io);
    session.startup_phase = .initialize;
    tracing.startupEvent(session.startup, .prepare);
    tracing.startupEvent(session.startup, .initialize);
    try t.expect(fail(&session, error.InitializeTimeout));
    try t.expect(!fail(&session, error.ServerDisconnected));

    const Expected = struct {
        outcome: []const u8,
        level: []const u8,
        code: ?[]const u8 = null,
        events: usize = 0,
    };
    const expected = [_]Expected{
        .{ .outcome = "ok", .level = "info", .events = 2 },
        .{ .outcome = "canceled", .level = "info", .code = "E0001", .events = 2 },
        .{ .outcome = "failed", .level = "err", .code = "E0010", .events = 2 },
        .{ .outcome = "canceled", .level = "info", .code = "E0001" },
        .{ .outcome = "timeout", .level = "err", .code = "E0002" },
        .{ .outcome = "timeout", .level = "err", .code = "E0002", .events = 1 },
    };
    var traces: [expected.len][]const u8 = undefined;
    var terminal: [expected.len]bool = @splat(false);
    var events: [expected.len]usize = @splat(0);
    var count: usize = 0;
    for (sink.lines.items) |line| {
        const log = try std.json.parseFromSliceLeaky(std.json.Value, a, line, .{});
        const trace_id = rpc.string(rpc.get(log, "trace")).?;
        try t.expect(!std.mem.eql(u8, trace_id, "0000000000000000"));
        const event = rpc.string(rpc.get(log, "event")).?;
        const start = std.mem.eql(u8, event, "app.lsp.request.submit") or
            std.mem.eql(u8, rpc.string(rpc.get(log, "phase")) orelse "", "prepare");
        if (start) {
            for (traces[0..count]) |other| try t.expect(!std.mem.eql(u8, other, trace_id));
            try t.expect(count < expected.len);
            traces[count] = trace_id;
            count += 1;
        }
        const index = for (traces[0..count], 0..) |id, i| {
            if (std.mem.eql(u8, id, trace_id)) break i;
        } else return error.UncorrelatedLogRecord;
        try t.expect(!terminal[index]);
        if (std.mem.endsWith(u8, event, ".finished")) {
            terminal[index] = true;
            const want = expected[index];
            try t.expectEqualStrings(want.outcome, rpc.string(rpc.get(log, "outcome")).?);
            try t.expectEqualStrings(want.level, rpc.string(rpc.get(log, "level")).?);
            try t.expect(rpc.integer(rpc.get(log, "elapsed_ms")) != null);
            if (want.code) |code|
                try t.expectEqualStrings(code, rpc.string(rpc.get(log, "code")).?)
            else
                try t.expect(rpc.get(log, "code") == null);
        } else if (!start) {
            events[index] += 1;
        }
        try t.expect(std.mem.indexOf(u8, line, "private-") == null);
    }
    try t.expectEqual(expected.len, count);
    for (terminal, events, expected) |finished, got, want| {
        try t.expect(finished);
        try t.expectEqual(want.events, got);
    }
}

/// Cancellation of a format request ends its child span, not the parent save span.
pub fn parentTrace(comptime Session: type) !void {
    const t = std.testing;
    const io = t.io;
    var sink = base.MemorySink.init(t.allocator, io);
    defer sink.deinit();
    const logger = base.Logger.init(sink.sink(), base.log.ioClock(&io), .debug);
    const clock = base.log.ioMonotonicClock(&io);
    const parent = base.log.Span.start(logger, clock, @fromBackingInt(0x123));
    var session: Session = .{
        .gpa = t.allocator,
        .exchange = .{ .io = io, .queue = .{ .generation = 1 } },
        .waker = undefined,
        .launch = undefined,
        .trace_config = .{ .logger = logger, .clock = clock },
    };
    try session.assistWithParent(1, .{
        .kind = .format,
        .position = .{},
        .revision = 1,
        .token = 1,
    }, parent.context());
    session.exchange.queue.finish(.{ .failure = .canceled });
    try t.expectEqual(@as(usize, 2), sink.lines.items.len);
    const Wire = struct {
        trace: []const u8,
        span: []const u8,
        parent_span: []const u8,
        outcome: ?[]const u8 = null,
    };
    const begin = try std.json.parseFromSlice(Wire, t.allocator, sink.lines.items[0], .{
        .ignore_unknown_fields = true,
    });
    defer begin.deinit();
    const end = try std.json.parseFromSlice(Wire, t.allocator, sink.lines.items[1], .{
        .ignore_unknown_fields = true,
    });
    defer end.deinit();
    try t.expectEqualStrings("0000000000000123", end.value.trace);
    try t.expectEqual(
        @backingInt(parent.context().span),
        try std.fmt.parseInt(u64, end.value.parent_span, 16),
    );
    try t.expectEqualStrings(begin.value.span, end.value.span);
    try t.expect(!std.mem.eql(u8, end.value.span, end.value.parent_span));
    try t.expectEqualStrings("canceled", end.value.outcome.?);
}
