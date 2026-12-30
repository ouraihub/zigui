const std = @import("std");
const base = @import("zigui_base");
const provider = @import("../root.zig");
const t = std.testing;
const Io = std.Io;

test "model URL rules preserve explicit model lists and only permit cleartext loopback" {
    const cases = [_]struct { provider.Protocol, []const u8, []const u8 }{
        .{ .openai_chat, "https://api.qnaigc.com", "https://api.qnaigc.com/v1/models" },
        .{ .openai_chat, "https://provider.test/v1/", "https://provider.test/v1/models" },
        .{ .openai_chat, "https://provider.test/other/models/", "https://provider.test/other/models" },
        .{ .openai_chat, "http://127.0.0.1:8899/proxy/", "http://127.0.0.1:8899/proxy/v1/models" },
        .{ .openai_chat, "https://provider.test/v1/proxy", "https://provider.test/v1/proxy/v1/models" },
        .{ .openai_responses, "https://provider.test", "https://provider.test/models" },
        .{ .openai_responses, "https://provider.test/proxy/", "https://provider.test/proxy/models" },
        .{ .openai_responses, "https://provider.test/v1/models/", "https://provider.test/v1/models" },
        .{ .anthropic_messages, "https://provider.test", "https://provider.test/v1/models" },
        .{ .anthropic_messages, "https://provider.test/proxy/v1/", "https://provider.test/proxy/v1/models" },
        .{ .anthropic_messages, "https://provider.test/v1/proxy", "https://provider.test/v1/proxy/models" },
        .{ .anthropic_messages, "https://provider.test/v10/proxy", "https://provider.test/v10/proxy/v1/models" },
        .{ .anthropic_messages, "https://provider.test/other/models/", "https://provider.test/other/models" },
    };
    for (cases) |item| {
        const got = try provider.modelsUrl(t.allocator, item[1], item[0]);
        defer t.allocator.free(got);
        try t.expectEqualStrings(item[2], got);
    }
    try t.expectError(error.ProviderHttpsRequired, provider.validateBaseUrl("http://api.example.test"));
    try t.expectError(error.ProviderHttpsRequired, provider.validateBaseUrl("http://localhost.example.test"));
    try t.expectError(error.ProviderHttpsRequired, provider.validateBaseUrl("http://127.0.0.1."));
    try t.expectError(error.InvalidProviderUrl, provider.validateBaseUrl("http://%6cocalhost"));
    try t.expectError(error.InvalidProviderUrl, provider.validateBaseUrl("https://user:secret@api.example.test"));
    try t.expectError(error.InvalidProviderUrl, provider.validateBaseUrl("https://api.example.test?api_key=secret"));
    try t.expectError(error.InvalidProviderUrl, provider.validateBaseUrl("https://api.example.test/a#frag"));
    const launch_url = try provider.launchBaseUrl(t.allocator, "http://localhost:8899/v1");
    defer t.allocator.free(launch_url);
    try t.expectEqualStrings("http://127.0.0.1:8899/v1", launch_url);
}

fn serveModels(listener: *Io.net.Server, redirect: bool) !void {
    const stream = try listener.accept(t.io);
    defer stream.close(t.io);
    var in_buffer: [8192]u8 = undefined;
    var out_buffer: [1024]u8 = undefined;
    var reader = stream.reader(t.io, &in_buffer);
    var writer = stream.writer(t.io, &out_buffer);
    var server: std.http.Server = .init(&reader.interface, &writer.interface);
    var req = try server.receiveHead();
    try t.expectEqualStrings("/v1/models", req.head.target);
    var headers = req.iterateHeaders();
    var authorized = false;
    while (headers.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "authorization")) {
            try t.expectEqualStrings("Bearer fake-test-key", header.value);
            authorized = true;
        }
    }
    try t.expect(authorized);
    if (redirect) {
        // Following this location would fail with a connection-policy error instead.
        try req.respond("", .{
            .status = .found,
            .extra_headers = &.{.{ .name = "Location", .value = "ftp://127.0.0.1/unexpected" }},
            .keep_alive = false,
        });
    } else {
        try req.respond(
            "{\"object\":\"list\",\"data\":[{\"id\":\"one\",\"irrelevant\":true},{\"id\":\"two\"},{\"id\":\"one\"}]}",
            .{ .keep_alive = false },
        );
    }
}

test "authenticated loopback model discovery deduplicates IDs and does not follow redirects" {
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    for ([_]bool{ false, true }) |redirect| {
        var listener = try address.listen(t.io, .{});
        defer listener.deinit(t.io);
        var server = try t.io.concurrent(serveModels, .{ &listener, redirect });
        defer _ = server.cancel(t.io) catch {};
        var url_buffer: [64]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buffer, "http://localhost:{d}/v1/models", .{listener.socket.address.getPort()});
        const token: base.CancelToken = .{};
        const result = provider.discover(t.allocator, t.io, url, .openai_chat, "fake-test-key", &token);
        if (redirect) {
            try t.expectError(error.ProviderRedirectRejected, result);
        } else {
            const models = try result;
            defer provider.freeModels(t.allocator, models);
            try t.expectEqual(@as(usize, 2), models.len);
            try t.expectEqualStrings("one", models[0]);
            try t.expectEqualStrings("two", models[1]);
        }
        try server.await(t.io);
    }
}

test "canceling model discovery after the peer receives the request closes the connection" {
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(t.io, .{});
    defer listener.deinit(t.io);
    var received: Io.Event = .unset;
    var server = try t.io.concurrent(stallModelRequest, .{ &listener, &received });
    defer _ = server.cancel(t.io) catch {};
    var buffer: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&buffer, "http://127.0.0.1:{d}/v1/models", .{listener.socket.address.getPort()});
    var token: base.CancelToken = .{};
    token.setTimeout(t.io, 4000);
    const probe = struct {
        fn run(target: []const u8, cancel: *const base.CancelToken) !void {
            const models = try provider.discover(t.allocator, t.io, target, .openai_chat, "fake-test-key", cancel);
            provider.freeModels(t.allocator, models);
        }
    }.run;
    var client = try t.io.concurrent(probe, .{ url, &token });
    defer {
        token.cancel();
        _ = client.await(t.io) catch {};
    }
    try received.waitTimeout(t.io, .{ .deadline = .fromNow(t.io, .{ .raw = .fromMilliseconds(3000), .clock = .awake }) });
    token.cancel();
    try t.expectError(error.Canceled, client.await(t.io));
    try server.await(t.io);
}

fn stallModelRequest(listener: *Io.net.Server, received: *Io.Event) !void {
    const stream = try listener.accept(t.io);
    defer stream.close(t.io);
    var in_buffer: [8192]u8 = undefined;
    var out_buffer: [1024]u8 = undefined;
    var reader = stream.reader(t.io, &in_buffer);
    var writer = stream.writer(t.io, &out_buffer);
    var server: std.http.Server = .init(&reader.interface, &writer.interface);
    _ = try server.receiveHead();
    received.set(t.io);
    if (reader.interface.takeByte()) |_| {
        return error.UnexpectedRequestBytes;
    } else |err| switch (err) {
        error.EndOfStream => {},
        error.ReadFailed => try t.expectEqual(error.ConnectionResetByPeer, reader.err.?),
    }
}
