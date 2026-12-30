//! Public SDK consumer. Only synthetic messages and an ephemeral loopback server.
const std = @import("std");
const ai = @import("zigui_ai");
const t = std.testing;
const Io = std.Io;
const Scenario = enum { normal, stream, unauthorized, limited, redirect, cut, timeout, cancel };
const first = "data: {\"choices\":[{\"delta\":{\"content\":\"第一段\"}}]}\n\n";
const last = "data: {\"choices\":[{\"delta\":{\"content\":\"。\"},\"finish_reason\":\"stop\"}]}\n\n" ++
    "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":3,\"completion_tokens\":2}}\n\n" ++
    "data: [DONE]\n\n";
const reply =
    \\{"choices":[{"message":{"role":"assistant","content":"第一段。"},"finish_reason":"stop"}],
    \\"usage":{"prompt_tokens":3,"completion_tokens":2}}
;

const Peer = struct {
    scenario: Scenario,
    observed: Io.Event = .unset,
    draft: [64]u8 = undefined,
    len: usize = 0,

    fn append(ptr: *anyopaque, bytes: []const u8) bool {
        const self: *Peer = @ptrCast(@alignCast(ptr));
        if (bytes.len > self.draft.len - self.len) return false;
        @memcpy(self.draft[self.len..][0..bytes.len], bytes);
        self.len += bytes.len;
        self.observed.set(t.io);
        return self.scenario != .cancel;
    }

    fn serve(self: *Peer, listener: *Io.net.Server) !void {
        const stream = try listener.accept(t.io);
        defer stream.close(t.io);
        var input: [4096]u8 = undefined;
        var output: [2048]u8 = undefined;
        var reader = stream.reader(t.io, &input);
        var writer = stream.writer(t.io, &output);
        var server = std.http.Server.init(&reader.interface, &writer.interface);
        var req = try server.receiveHead();
        try t.expectEqual(.POST, req.head.method);
        try t.expectEqualStrings("/team/chat/completions", req.head.target);
        var headers = req.iterateHeaders();
        var authorized = false;
        while (headers.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "authorization")) {
                try t.expectEqualStrings("Bearer synthetic", h.value);
                authorized = true;
            }
        }
        try t.expect(authorized);
        var buf: [4096]u8 = undefined;
        const size = req.head.content_length orelse return error.MissingLength;
        try t.expect(size <= buf.len);
        const body = buf[0..@intCast(size)];
        try req.readerExpectNone(&.{}).readSliceAll(body);
        try t.expect(std.mem.find(u8, body, "synthetic") == null);
        const doc = try std.json.parseFromSlice(std.json.Value, t.allocator, body, .{});
        defer doc.deinit();
        const fields = doc.value.object;
        try t.expectEqual(self.scenario != .normal, fields.get("stream").?.bool);
        try t.expectEqualStrings("high", fields.get("reasoning_effort").?.string);
        try t.expectEqual(256, fields.get("max_tokens").?.integer);
        const messages = fields.get("messages").?.array.items;
        const parts = messages[1].object.get("content").?.array.items;
        const image = parts[1].object.get("image_url").?.object.get("url").?.string;
        try t.expectEqualStrings("data:image/png;base64,iVBORw0KGgo=", image);
        const func = fields.get("tools").?.array.items[0].object.get("function").?.object;
        try t.expectEqualStrings("read", func.get("name").?.string);
        try t.expectEqualStrings("object", func.get("parameters").?.object.get("type").?.string);
        switch (self.scenario) {
            .normal => try req.respond(reply, .{ .keep_alive = false }),
            .stream => {
                var out = try req.respondStreaming(&.{}, .{ .respond_options = .{
                    .keep_alive = false,
                    .extra_headers = &.{.{ .name = "Content-Type", .value = "text/event-stream" }},
                } });
                try out.writer.writeAll(first);
                try out.flush();
                // Do not even produce the suffix until the caller has received the first delta.
                try self.observed.waitTimeout(t.io, .{ .deadline = .fromNow(t.io, .{
                    .raw = .fromSeconds(2),
                    .clock = .awake,
                }) });
                try out.writer.writeAll(last);
                try out.end();
            },
            .cancel => try req.respond(first ++ last, .{ .keep_alive = false }),
            .unauthorized => try req.respond("{\"error\":\"private\"}", .{
                .status = .unauthorized,
                .keep_alive = false,
            }),
            .limited => try req.respond(first ++ last, .{
                .status = .too_many_requests,
                .keep_alive = false,
            }),
            .redirect => try req.respond(first ++ last, .{
                .status = .temporary_redirect,
                .extra_headers = &.{.{ .name = "Location", .value = "/do-not-follow" }},
                .keep_alive = false,
            }),
            .cut => {
                try writer.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 999\r\n\r\n" ++
                    first ++ last);
                try writer.interface.flush();
            },
            .timeout => {
                // Wait for the client's deadline to close the connection before any headers.
                if (reader.interface.takeByte()) |_| return error.ExtraBytes else |err| switch (err) {
                    error.EndOfStream => {},
                    error.ReadFailed => try t.expectEqual(error.ConnectionResetByPeer, reader.err.?),
                }
            },
        }
    }
};

fn example(scenario: Scenario) !void {
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(t.io, .{});
    defer listener.deinit(t.io);
    var peer: Peer = .{ .scenario = scenario };
    var server = try t.io.concurrent(Peer.serve, .{ &peer, &listener });
    defer _ = server.cancel(t.io) catch {};
    var buf: [80]u8 = undefined;
    const url = try std.fmt.bufPrint(&buf, "http://127.0.0.1:{d}/team/", .{
        listener.socket.address.getPort(),
    });
    const client: ai.Client = .{ .allocator = t.allocator, .io = t.io };
    const token: ai.CancelToken = .{};
    var status: ?u16 = 599;
    const req: ai.Request = .{
        .http_status = &status,
        .target = .{
            .base_url = url,
            .model = "fixture",
            .key = "synthetic",
            .streaming = true,
            .tools = true,
            .vision = true,
            .reasoning = true,
        },
        .messages = &.{
            .{ .system = "Read only" },
            .{ .user = .{ .text = "说明图片", .images = &.{.{
                .format = .png,
                .bytes = "\x89PNG\r\n\x1a\n",
            }} } },
        },
        .tools = &.{.{ .name = "read", .description = "Read", .parameters = "{\"type\":\"object\"}" }},
        .max_output = 256,
        .effort = .high,
        .cancel = &token,
        .timeout_ms = if (scenario == .timeout) 500 else 5000,
    };
    const result = if (scenario == .normal)
        client.complete(req)
    else
        client.stream(req, .{ .ptr = &peer, .on_text = Peer.append });
    if (result) |response| {
        var answer = response;
        defer answer.deinit();
        try t.expect(scenario == .normal or scenario == .stream);
        try t.expectEqual(@as(?u16, 200), status);
        try t.expectEqualStrings("第一段。", answer.text);
        try t.expectEqual(.stop, answer.finish);
        try t.expectEqual(3, answer.usage.input.?);
        try t.expectEqual(2, answer.usage.output.?);
        if (scenario == .stream) try t.expectEqualStrings(answer.text, peer.draft[0..peer.len]);
    } else |err| {
        const expected: ai.Error = switch (scenario) {
            .normal, .stream => return err,
            .limited => error.RateLimited,
            .unauthorized => error.Unauthorized,
            .redirect => error.RedirectRejected,
            .timeout => error.Timeout,
            .cut => error.IncompleteResponse,
            .cancel => error.Canceled,
        };
        try t.expectEqual(expected, err);
        switch (scenario) {
            .unauthorized => try t.expectEqual(@as(?u16, 401), status),
            .limited => try t.expectEqual(@as(?u16, 429), status),
            .timeout => try t.expect(status == null),
            else => {},
        }
        if (scenario == .cancel) try t.expectEqualStrings("第一段", peer.draft[0..peer.len]);
        if (scenario != .cancel and scenario != .cut) try t.expectEqual(0, peer.len);
    }
    try server.await(t.io);
}

test "ordinary and streamed replies give the same final answer and usage" {
    try example(.normal);
    try example(.stream);
}

test "errors never stream, redirects never replay, framing wins over DONE" {
    try example(.unauthorized);
    try example(.limited);
    try example(.redirect);
    try example(.cut);
}

test "a stopped consumer or an expired request cannot deliver a result" {
    try example(.cancel);
    try example(.timeout);
}
