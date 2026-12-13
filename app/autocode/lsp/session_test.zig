//! Simulated server responses exercise the real session queue without a subprocess.
const std = @import("std");
const rpc = @import("protocol.zig");
const model = @import("model.zig");
const proc = @import("zigui_proc");
const State = @import("autocode_language_contract").State;

// Simulate a completed write without retaining a second copy of a queued span.
fn dispatch(exchange: *@import("session_exchange.zig").Exchange) !void {
    var req = exchange.queue.next() orelse return error.MissingRequest;
    const sent = exchange.queue.dispatch(&req, exchange.stopping, exchange.update.failure);
    try std.testing.expect(sent);
}

pub fn definitionFreshness(comptime Session: type, comptime receive: anytype) !void {
    const t = std.testing;
    var session: Session = .{
        .gpa = t.allocator,
        .exchange = .{ .io = t.io },
        .waker = undefined,
        .launch = undefined,
    };
    defer session.exchange.deinit();
    try session.select(.{
        .generation = 7,
        .uri = "file:///a.zig",
        .language_id = "zig",
        .text = "const a = 0;",
    });
    const point: rpc.Position = .{ .line = 0, .character = 0 };
    try session.definition(7, point);
    try dispatch(&session.exchange);
    try session.definition(7, point);
    try t.expectError(error.StaleDocument, session.definition(6, point));
    var parsed = std.heap.ArenaAllocator.init(t.allocator);
    defer parsed.deinit();
    const a = parsed.allocator();
    const stale = try rpc.envelope("{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":null}", a);
    try t.expect(!(try receive(&session, stale)));
    try dispatch(&session.exchange);
    const current = try rpc.envelope("{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":null}", a);
    try t.expect(try receive(&session, current));
    var result = session.take();
    defer result.deinit();
    try t.expectEqual(@as(u64, 7), result.definition.?.generation);
    try t.expect(result.definition.?.locations.len == 0 and result.definition.?.empty);
}

pub fn assistanceFreshness(
    comptime Session: type,
    comptime next: anytype,
    comptime send: anytype,
    comptime cancel: anytype,
    comptime receive: anytype,
) !void {
    const t = std.testing;
    var session: Session = .{
        .gpa = t.allocator,
        .exchange = .{ .io = t.io },
        .waker = undefined,
        .launch = undefined,
    };
    defer session.exchange.deinit();
    const uri = "file:///a.zig";
    var doc = model.Document{
        .generation = 7,
        .uri = uri,
        .language_id = "zig",
        .text = "const a = 0;",
    };
    try session.select(doc);
    var selected = next(&session.exchange).select.?;
    defer selected.arena.deinit();

    var scratch: [512]u8 = undefined;
    var output: [2048]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&output);
    const tx: @import("session_request.zig").Writer = .{ .pipe = &writer, .scratch = &scratch };
    const req: State.AssistRequest = .{
        .kind = .hover,
        .position = .{ .line = 1, .character = 2 },
        .revision = 9,
        .token = 30,
    };
    try session.definition(7, .{ .line = 0, .character = 0 });
    try session.assist(7, req);
    try t.expectError(error.StaleDocument, session.assist(6, req));
    var invalid = req;
    invalid.position.character = std.math.maxInt(u32);
    try t.expectError(error.InvalidPosition, session.assist(7, invalid));
    try send(&session.exchange, tx, uri, next(&session.exchange).request);
    try send(&session.exchange, tx, uri, next(&session.exchange).request);

    var signature = req;
    signature.kind = .signature;
    signature.token += 1;
    try session.assist(7, signature);

    var parsed = std.heap.ArenaAllocator.init(t.allocator);
    defer parsed.deinit();
    const a = parsed.allocator();
    const stale = try rpc.envelope(
        \\{"jsonrpc":"2.0","id":4,"result":{"contents":"old"}}
    , a);
    try t.expect(!(try receive(&session, stale)));
    try send(&session.exchange, tx, uri, next(&session.exchange).request);
    try t.expect(try receive(&session, try rpc.envelope(
        \\{"jsonrpc":"2.0","id":3,"result":null}
    , a)));
    {
        var inbound = std.heap.ArenaAllocator.init(t.allocator);
        defer inbound.deinit();
        const response = try inbound.allocator().dupe(u8,
            \\{"jsonrpc":"2.0","id":5,"result":{"signatures":[{"label":"fn f()"}]}}
        );
        try t.expect(try receive(&session, try rpc.envelope(response, inbound.allocator())));
        @memset(response, 0);
    }
    var update = session.take();
    defer update.deinit();
    try t.expect(update.definition != null);
    try t.expectEqual(@as(u64, 7), update.assistance.?.generation);
    try t.expectEqual(signature, update.assistance.?.result.request);
    try t.expectEqualStrings("fn f()", update.assistance.?.result.text);
    var drained = session.take();
    defer drained.deinit();
    try t.expect(drained.assistance == null);

    var completion = signature;
    completion.kind = .completion;
    completion.token += 1;
    try session.assist(7, completion);
    try send(&session.exchange, tx, uri, next(&session.exchange).request);
    doc.generation += 1;
    try session.select(doc);
    try cancel(&session.exchange, tx);
    const late = try rpc.envelope(
        \\{"jsonrpc":"2.0","id":6,"result":[{"label":"stale"}]}
    , a);
    try t.expect(!(try receive(&session, late)));

    var reader: std.Io.Reader = .fixed(writer.buffered());
    var frames = proc.StdioReader.init(&reader, &scratch);
    const methods = [_][]const u8{
        "textDocument/definition",
        "textDocument/hover",
        "textDocument/signatureHelp",
        "textDocument/completion",
    };
    for (methods, 3..) |method, id| {
        const message = try rpc.envelope((try frames.next()).?, a);
        try t.expectEqualStrings(method, rpc.string(rpc.get(message, "method")).?);
        try t.expectEqual(@as(?i64, @intCast(id)), rpc.integer(rpc.get(message, "id")));
        const params = rpc.get(message, "params").?;
        const document = rpc.get(params, "textDocument").?;
        try t.expectEqualStrings(uri, rpc.string(rpc.get(document, "uri")).?);
        const position = rpc.get(params, "position").?;
        try t.expectEqual(@as(?i64, if (id == 3) 0 else 1), rpc.integer(rpc.get(position, "line")));
        try t.expectEqual(
            @as(?i64, if (id == 3) 0 else 2),
            rpc.integer(rpc.get(position, "character")),
        );
    }
    const cancelled = try rpc.envelope((try frames.next()).?, a);
    try t.expectEqualStrings("$/cancelRequest", rpc.string(rpc.get(cancelled, "method")).?);
    try t.expectEqual(@as(?i64, 6), rpc.integer(rpc.get(rpc.get(cancelled, "params").?, "id")));
    try t.expectEqual(null, try frames.next());
}

pub fn assistanceOwnership(comptime Session: type, comptime receive: anytype) !void {
    const t = std.testing;
    var session: Session = .{
        .gpa = t.allocator,
        .exchange = .{ .io = t.io },
        .waker = undefined,
        .launch = undefined,
    };
    defer session.exchange.deinit();
    try session.select(.{
        .generation = 7,
        .uri = "file:///a.zig",
        .language_id = "zig",
        .text = "const a = 0;",
    });
    var req: State.AssistRequest = .{
        .kind = .hover,
        .position = .{ .line = 0, .character = 0 },
        .revision = 9,
        .token = 30,
    };
    try session.assist(7, req);
    try dispatch(&session.exchange);

    var parsed = std.heap.ArenaAllocator.init(t.allocator);
    defer parsed.deinit();
    const a = parsed.allocator();
    const hover = try rpc.envelope(
        \\{"jsonrpc":"2.0","id":3,"result":{"contents":"documentation"}}
    , a);
    try t.expect(try receive(&session, hover));
    try t.expectEqualStrings("documentation", session.exchange.update.assistance.?.result.text);
    try t.expect(!(try receive(&session, hover)));

    req.token += 1;
    try session.assist(7, req);
    try t.expect(session.exchange.update.assistance == null);
    try dispatch(&session.exchange);
    const rejected = try rpc.envelope(
        \\{"jsonrpc":"2.0","id":4,"error":{"code":-32601,"message":"unsupported"}}
    , a);
    try t.expect(try receive(&session, rejected));
    try t.expectEqual(req, session.exchange.update.assistance.?.result.request);
    try t.expectEqualStrings("", session.exchange.update.assistance.?.result.text);

    req.kind = .completion;
    req.token += 1;
    try session.assist(7, req);
    try dispatch(&session.exchange);
    const choices = try rpc.envelope(
        \\{"jsonrpc":"2.0","id":5,"result":[{"label":"choice"}]}
    , a);
    try t.expect(try receive(&session, choices));
    try t.expectEqualStrings("choice", session.exchange.update.assistance.?.result.items[0].insert);
    try session.select(null);
    try t.expect(session.exchange.update.assistance == null);
}

pub fn pullFreshness(comptime Session: type, comptime receive: anytype) !void {
    const t = std.testing;
    var session: Session = .{
        .gpa = t.allocator,
        .exchange = .{ .io = t.io },
        .waker = undefined,
        .launch = undefined,
    };
    defer session.exchange.deinit();
    var doc: model.Document = .{
        .generation = 1,
        .uri = "file:///main.zig",
        .language_id = "zig",
        .text = "abc",
    };
    try session.select(doc);
    try session.assist(1, .{ .kind = .pull, .position = .{}, .revision = 1, .token = 1 });
    try dispatch(&session.exchange);
    doc.generation += 1;
    try session.select(doc);
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expect(!try receive(&session, try rpc.envelope(
        \\{"jsonrpc":"2.0","id":3,"result":{"kind":"full","items":[]}}
    , a)));
    try session.assist(2, .{ .kind = .pull, .position = .{}, .revision = 2, .token = 2 });
    try dispatch(&session.exchange);
    try t.expect(try receive(&session, try rpc.envelope(
        \\{"jsonrpc":"2.0","id":4,"result":{"kind":"full","items":[{"message":"local",
        \\"range":{"start":{"line":0,"character":0},"end":{"line":0,"character":1}}}],
        \\"relatedDocuments":{"file:///other.zig":{"kind":"full","items":[]}}}}
    , a)));
    var update = session.take();
    defer update.deinit();
    try t.expectEqual(@as(u64, 2), update.diagnostics.?.generation);
    try t.expectEqualStrings("local", update.diagnostics.?.items[0].message);
}

test {
    _ = model;
    _ = rpc;
}
