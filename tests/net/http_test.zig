//! N01 exercises real sockets on ephemeral IPv4 loopback ports, never external services.
const std = @import("std");
const net = @import("zigui_net");
const base = @import("zigui_base");
const t = std.testing;
const Io = std.Io;
const http = net.http;
const Listener = Io.net.Server;
const ServerRequest = std.http.Server.Request;

fn listen() !Listener {
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    return address.listen(t.io, .{});
}

fn url(listener: *const Listener, buffer: []u8) []const u8 {
    // All callers supply enough room for an IPv4 loopback URL and port.
    return std.fmt.bufPrint(buffer, "http://127.0.0.1:{d}/start", .{
        listener.socket.address.getPort(),
    }) catch unreachable;
}

fn ms(duration: i64) Io.Clock.Duration {
    return .{ .raw = .fromMilliseconds(duration), .clock = .awake };
}

fn wait(event: *Io.Event) !void {
    try event.waitTimeout(t.io, .{ .deadline = .fromNow(t.io, ms(2000)) });
}

// Error paths join outstanding tasks before releasing their borrowed state. The test
// body checks the actual task results; cleanup must not replace the original test failure.
fn stop(future: anytype) void {
    _ = future.cancel(t.io) catch |err| {
        if (err != error.Canceled) std.debug.print("Loopback task: {t}\n", .{err});
        return;
    };
}

fn discard(_: *anyopaque, _: []const u8) http.ChunkSink.Action {
    return .more;
}

fn ignoreChunks() http.ChunkSink {
    return .{ .ptr = @constCast(&{}), .on_chunk = discard };
}

const Connection = struct {
    stream: Io.net.Stream,
    read_buffer: [8192]u8 = undefined,
    write_buffer: [1024]u8 = undefined,
    reader: Io.net.Stream.Reader = undefined,
    writer: Io.net.Stream.Writer = undefined,
    server: std.http.Server = undefined,

    fn init(self: *Connection, listener: *Listener) !void {
        self.* = .{ .stream = try listener.accept(t.io) };
        self.reader = self.stream.reader(t.io, &self.read_buffer);
        self.writer = self.stream.writer(t.io, &self.write_buffer);
        self.server = .init(&self.reader.interface, &self.writer.interface);
    }

    fn deinit(self: *Connection) void {
        self.stream.close(t.io);
    }

    fn head(self: *Connection) !ServerRequest {
        return self.server.receiveHead();
    }
};

const Events = struct {
    parser: net.Sse,
    first: Io.Event = .unset,
    count: usize = 0,
    err: ?anyerror = null,

    fn sink(self: *Events) http.ChunkSink {
        return .{ .ptr = self, .on_chunk = onChunk };
    }

    fn onChunk(ptr: *anyopaque, chunk: []const u8) http.ChunkSink.Action {
        const self: *Events = @ptrCast(@alignCast(ptr));
        self.receive(chunk) catch |err| {
            self.err = err;
            return .stop;
        };
        return .more;
    }

    fn receive(self: *Events, chunk: []const u8) !void {
        var it = self.parser.feed(chunk);
        const expected: []const []const u8 = &.{ "first", "second", "last" };
        while (try it.next()) |event| {
            try t.expect(self.count < expected.len);
            try t.expectEqualStrings(expected[self.count], event.data);
            self.count += 1;
            if (self.count == 1) self.first.set(t.io);
        }
    }
};

fn sseResponse(req: *ServerRequest) !std.http.BodyWriter {
    return req.respondStreaming(&.{}, .{ .respond_options = .{
        .keep_alive = false,
        .extra_headers = &.{.{ .name = "Content-Type", .value = "text/event-stream" }},
    } });
}

fn writeEvent(writer: *std.http.BodyWriter, bytes: []const u8) !void {
    try writer.writer.writeAll(bytes);
    try writer.flush();
}

fn serveEvents(listener: *Listener, first: *Io.Event) !void {
    var conn: Connection = undefined;
    try conn.init(listener);
    defer conn.deinit();
    var req = try conn.head();
    try t.expectEqualStrings("/start", req.head.target);
    var writer = try sseResponse(&req);
    try writeEvent(&writer, "data: first\r\n\r\n");
    try Io.sleep(t.io, ms(100).raw, .awake);
    // Do not send more until the client proves it consumed the first event.
    try wait(first);
    try writeEvent(&writer, "data: second\n\n");
    try Io.sleep(t.io, ms(100).raw, .awake);
    try writeEvent(&writer, "data: last\n\n");
    try writer.end();
}

test "loopback delivers SSE incrementally before later HTTP chunks exist" {
    var events: Events = .{ .parser = net.Sse.init(t.allocator) };
    defer events.parser.deinit();
    var listener = try listen();
    defer listener.deinit(t.io);
    var server = try t.io.concurrent(serveEvents, .{ &listener, &events.first });
    defer stop(&server);
    var token: base.CancelToken = .{};
    var buffer: [64]u8 = undefined;
    const result = http.stream(t.allocator, t.io, .{
        .url = url(&listener, &buffer),
        .cancel = &token,
        .timeout_ms = 3000,
    }, events.sink());
    if (events.err) |err| return err;
    try t.expectEqual(.ok, try result);
    try server.await(t.io);
    try t.expectEqual(3, events.count);
}

fn stall(listener: *Listener, send_first: bool, received: *Io.Event, release: *Io.Event) !void {
    var conn: Connection = undefined;
    try conn.init(listener);
    defer conn.deinit();
    var req = try conn.head();
    if (send_first) {
        var writer = try sseResponse(&req);
        try writeEvent(&writer, "data: first\n\n");
    }
    received.set(t.io);
    try wait(release);
    // The server withheld all remaining bytes until the client returned. The canceled
    // client must also have closed the connection by then.
    var byte: [1]u8 = undefined;
    var buffers: [1][]u8 = .{&byte};
    if (conn.reader.interface.readVec(&buffers)) |_| {
        return error.UnexpectedClientBytes;
    } else |err| switch (err) {
        error.EndOfStream => {},
        error.ReadFailed => try t.expectEqual(error.ConnectionResetByPeer, conn.reader.err.?),
    }
}

fn streamEvents(req: http.Request, sink: http.ChunkSink) http.Error!std.http.Status {
    return http.stream(t.allocator, t.io, req, sink);
}

test "cancel during a stalled body read returns within 100 ms and closes the socket" {
    var received: Io.Event = .unset;
    var release: Io.Event = .unset;
    var events: Events = .{ .parser = net.Sse.init(t.allocator) };
    defer events.parser.deinit();
    var listener = try listen();
    defer listener.deinit(t.io);
    var server = try t.io.concurrent(stall, .{ &listener, true, &received, &release });
    defer stop(&server);
    var token: base.CancelToken = .{};
    var buffer: [64]u8 = undefined;
    const req: http.Request = .{
        .url = url(&listener, &buffer),
        .cancel = &token,
        .timeout_ms = 1500,
    };
    var client = try t.io.concurrent(streamEvents, .{ req, events.sink() });
    defer stop(&client);
    try wait(&received);
    try wait(&events.first);
    // Let the reader reenter the blocking read after processing the first event.
    try Io.sleep(t.io, ms(20).raw, .awake);
    const canceled_at = Io.Timestamp.now(t.io, .awake);
    token.cancel();
    const result = client.await(t.io);
    const elapsed = canceled_at.durationTo(Io.Timestamp.now(t.io, .awake));
    release.set(t.io);
    try t.expectError(error.Canceled, result);
    try t.expect(elapsed.nanoseconds <= 100 * std.time.ns_per_ms);
    try t.expectEqual(1, events.count);
    try server.await(t.io);
}

test "timeout interrupts a stalled response head and closes the socket" {
    var received: Io.Event = .unset;
    var release: Io.Event = .unset;
    var listener = try listen();
    defer listener.deinit(t.io);
    var server = try t.io.concurrent(stall, .{ &listener, false, &received, &release });
    defer stop(&server);
    var token: base.CancelToken = .{};
    var buffer: [64]u8 = undefined;
    const start = Io.Timestamp.now(t.io, .awake);
    const result = http.stream(t.allocator, t.io, .{
        .url = url(&listener, &buffer),
        .cancel = &token,
        .timeout_ms = 200,
    }, ignoreChunks());
    const elapsed = start.durationTo(Io.Timestamp.now(t.io, .awake));
    release.set(t.io);
    try t.expectError(error.Timeout, result);
    try t.expect(received.isSet());
    try t.expect(elapsed.nanoseconds >= 200 * std.time.ns_per_ms);
    try server.await(t.io);
}

fn checkHeaders(req: *const ServerRequest, private: bool) !void {
    var count: usize = 0;
    var public = false;
    var headers = req.iterateHeaders();
    while (headers.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "accept")) {
            try t.expectEqualStrings("text/event-stream", header.value);
            public = true;
        }
        if (std.ascii.eqlIgnoreCase(header.name, "authorization") or
            std.ascii.eqlIgnoreCase(header.name, "cookie") or
            std.ascii.eqlIgnoreCase(header.name, "x-provider-secret"))
        {
            try t.expect(private);
            try t.expectEqualStrings("private", header.value);
            count += 1;
        }
    }
    try t.expect(public);
    try t.expectEqual(@as(usize, if (private) 3 else 0), count);
}

fn redirect(req: *ServerRequest, location: []const u8) !void {
    try req.respond("", .{
        .status = .temporary_redirect,
        .keep_alive = false,
        .extra_headers = &.{.{ .name = "Location", .value = location }},
    });
}

fn serveRedirects(original: *Listener, other: *Listener) !void {
    var conn: Connection = undefined;
    for (0..4) |hop| {
        try conn.init(if (hop == 2) other else original);
        defer conn.deinit();
        var req = try conn.head();
        try checkHeaders(&req, hop < 2);
        const targets = [_][]const u8{ "/start", "/same", "/start", "/start" };
        try t.expectEqualStrings(targets[hop], req.head.target);
        var buffer: [64]u8 = undefined;
        switch (hop) {
            0 => try redirect(&req, "same"),
            1 => try redirect(&req, url(other, &buffer)),
            2 => try redirect(&req, url(original, &buffer)),
            3 => try req.respond("", .{ .status = .no_content, .keep_alive = false }),
            else => unreachable,
        }
    }
}

test "same-origin redirects retain credentials; a port change strips them for all later hops" {
    var original = try listen();
    defer original.deinit(t.io);
    var other = try listen();
    defer other.deinit(t.io);
    var server = try t.io.concurrent(serveRedirects, .{ &original, &other });
    defer stop(&server);
    var token: base.CancelToken = .{};
    var buffer: [64]u8 = undefined;
    try t.expectEqual(.no_content, try http.stream(t.allocator, t.io, .{
        .url = url(&original, &buffer),
        .cancel = &token,
        .timeout_ms = 2000,
        .headers = &.{
            .{ .name = "aUtHoRiZaTiOn", .value = "private", .forward_cross_origin = true },
            .{ .name = "Cookie", .value = "private", .forward_cross_origin = true },
            .{ .name = "X-Provider-Secret", .value = "private" },
            .{ .name = "Accept", .value = "text/event-stream", .forward_cross_origin = true },
        },
    }, ignoreChunks()));
    try server.await(t.io);
}

fn serveLoop(listener: *Listener) !void {
    for (0..6) |_| {
        var conn: Connection = undefined;
        try conn.init(listener);
        defer conn.deinit();
        var req = try conn.head();
        try redirect(&req, "/start");
    }
}

test "redirect limit is five followed hops" {
    var listener = try listen();
    defer listener.deinit(t.io);
    var server = try t.io.concurrent(serveLoop, .{&listener});
    defer stop(&server);
    var token: base.CancelToken = .{};
    var buffer: [64]u8 = undefined;
    try t.expectError(error.TooManyHttpRedirects, http.stream(t.allocator, t.io, .{
        .url = url(&listener, &buffer),
        .cancel = &token,
        .timeout_ms = 2000,
    }, ignoreChunks()));
    try server.await(t.io);
}

fn servePost(listener: *Listener) !void {
    var conn: Connection = undefined;
    try conn.init(listener);
    defer conn.deinit();
    var req = try conn.head();
    try t.expectEqual(.POST, req.head.method);
    try t.expectEqual(@as(?u64, 7), req.head.content_length);
    var body: [7]u8 = undefined;
    try req.readerExpectNone(&.{}).readSliceAll(&body);
    try t.expectEqualStrings("payload", &body);
    // Return an error status with an incomplete, length-delimited body.
    try conn.writer.interface.writeAll("HTTP/1.1 400 Bad Request\r\nContent-Length: 5\r\n\r\nno");
    try conn.writer.interface.flush();
}

test "POST sends its body and a truncated response is not successful" {
    var listener = try listen();
    defer listener.deinit(t.io);
    var server = try t.io.concurrent(servePost, .{&listener});
    defer stop(&server);
    var token: base.CancelToken = .{};
    var buffer: [64]u8 = undefined;
    try t.expectError(error.HttpBodyTruncated, http.stream(t.allocator, t.io, .{
        .method = .POST,
        .url = url(&listener, &buffer),
        .body = "payload",
        .cancel = &token,
        .timeout_ms = 2000,
    }, ignoreChunks()));
    try server.await(t.io);
}

fn receiveUpload(listener: *Listener, payload: []const u8) !void {
    var conn: Connection = undefined;
    try conn.init(listener);
    defer conn.deinit();
    var req = try conn.head();
    try t.expectEqual(.POST, req.head.method);
    try t.expectEqualStrings("/start", req.head.target);
    try t.expectEqual(payload.len, req.head.content_length.?);
    const reader = req.readerExpectNone(&.{});
    var buffer: [4096]u8 = undefined;
    var rest = payload;
    while (rest.len != 0) {
        const part = buffer[0..@min(buffer.len, rest.len)];
        try reader.readSliceAll(part);
        try t.expectEqualSlices(u8, rest[0..part.len], part);
        rest = rest[part.len..];
    }
    try req.respond("", .{ .keep_alive = false, .status = .no_content });
}

test "direct POST preserves a binary payload larger than a native read buffer" {
    var listener = try listen();
    defer listener.deinit(t.io);
    const payload = try t.allocator.alloc(u8, 256 * 1024 + 17);
    defer t.allocator.free(payload);
    for (payload, 0..) |*byte, i| byte.* = @truncate(i);
    var server = try t.io.concurrent(receiveUpload, .{ &listener, payload });
    defer stop(&server);
    const token: base.CancelToken = .{};
    var buffer: [64]u8 = undefined;
    try t.expectEqual(.no_content, try http.streamDirect(t.allocator, t.io, .{
        .method = .POST,
        .body = payload,
        .url = url(&listener, &buffer),
        .cancel = &token,
        .timeout_ms = 5000,
    }, ignoreChunks()));
    try server.await(t.io);
}

test "direct requests reject invalid origins, framing and deadlines before dispatch" {
    var token: base.CancelToken = .{};
    var req: http.Request = .{ .url = "http://127.0.0.1:1/", .cancel = &token };
    for ([_][]const u8{
        "http://example.invalid/",
        "https://user@relay.invalid/",
        "http://127.0.0.1:1/#fragment",
        "http://127.0.0.1:1/\r\nInjected: yes",
    }) |bad| {
        req.url = bad;
        try t.expectError(error.InvalidUrl, http.streamDirect(t.allocator, t.io, req, ignoreChunks()));
    }
    req.url = "http://127.0.0.1:1/";
    req.headers = &.{.{ .name = "Content-Length", .value = "5" }};
    try t.expectError(error.InvalidHeader, http.streamDirect(t.allocator, t.io, req, ignoreChunks()));
    req.headers = &.{.{ .name = "Accept", .value = "text/plain\r\nx:y" }};
    try t.expectError(error.InvalidHeader, http.streamDirect(t.allocator, t.io, req, ignoreChunks()));
    req.headers = &.{};
    req.body = "not a GET body";
    try t.expectError(error.UnsupportedMethod, http.streamDirect(t.allocator, t.io, req, ignoreChunks()));
    req.body = null;
    req.timeout_ms = 0;
    try t.expectError(error.Timeout, http.streamDirect(t.allocator, t.io, req, ignoreChunks()));
    token.cancel();
    try t.expectError(error.Canceled, http.streamDirect(t.allocator, t.io, req, ignoreChunks()));
}

test "request rejects injected framing, pre-cancel and expired token before connecting" {
    var token: base.CancelToken = .{};
    var req: http.Request = .{ .url = "http://127.0.0.1:1/\r\nInjected:yes", .cancel = &token };
    try t.expectError(error.InvalidUrl, http.stream(t.allocator, t.io, req, ignoreChunks()));
    req.url = "http://127.0.0.1:1/";
    req.headers = &.{.{ .name = "Transfer-Encoding", .value = "chunked" }};
    try t.expectError(error.InvalidHeader, http.stream(t.allocator, t.io, req, ignoreChunks()));
    token.setTimeout(t.io, 0);
    try t.expectError(error.Timeout, http.stream(t.allocator, t.io, req, ignoreChunks()));
    token.cancel();
    try t.expectError(error.Canceled, http.stream(t.allocator, t.io, req, ignoreChunks()));
}
