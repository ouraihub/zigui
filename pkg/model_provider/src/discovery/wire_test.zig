const std = @import("std");
const base = @import("zigui_base");
const provider = @import("../root.zig");
const t = std.testing;
const Io = std.Io;

const fake_key = "synthetic-wire-test-only";
const endpoint = "/router/v1/proxy/models";

const Page = struct {
    target: []const u8,
    body: []const u8,
    status: std.http.Status = .ok,
    headers: []const std.http.Header = &.{},
};

fn servePages(listener: *Io.net.Server, protocol: provider.Protocol, key: []const u8, pages: []const Page, finished: *Io.Event) !void {
    defer finished.set(t.io);
    for (pages) |page| {
        const stream = try listener.accept(t.io);
        defer stream.close(t.io);
        var in_buffer: [8192]u8 = undefined;
        var out_buffer: [1024]u8 = undefined;
        var reader = stream.reader(t.io, &in_buffer);
        var writer = stream.writer(t.io, &out_buffer);
        var server: std.http.Server = .init(&reader.interface, &writer.interface);
        var req = try server.receiveHead();
        try t.expectEqual(.GET, req.head.method);
        try t.expectEqualStrings(page.target, req.head.target);
        try expectHeader(&req, "accept", "application/json");
        if (protocol == .anthropic_messages) {
            try expectHeader(&req, "authorization", null);
            try expectHeader(&req, "x-api-key", if (key.len == 0) null else key);
            try expectHeader(&req, "anthropic-version", "2023-06-01");
        } else {
            try expectHeader(&req, "authorization", "Bearer " ++ fake_key);
            try expectHeader(&req, "x-api-key", null);
            try expectHeader(&req, "anthropic-version", null);
        }
        try req.respond(page.body, .{ .status = page.status, .extra_headers = page.headers, .keep_alive = false });
    }
}

fn expectHeader(req: *std.http.Server.Request, name: []const u8, expected: ?[]const u8) !void {
    var headers = req.iterateHeaders();
    var found: ?[]const u8 = null;
    while (headers.next()) |header| {
        if (!std.ascii.eqlIgnoreCase(header.name, name)) continue;
        try t.expect(found == null);
        found = header.value;
    }
    if (expected) |value| {
        try t.expect(found != null);
        try t.expectEqualStrings(value, found.?);
    } else try t.expectEqual(null, found);
}

const Expected = union(enum) {
    models: []const []const u8,
    failure: anyerror,
};

fn expectDiscovery(protocol: provider.Protocol, key: []const u8, pages: []const Page, expected: Expected) !void {
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(t.io, .{});
    defer listener.deinit(t.io);
    var finished: Io.Event = .unset;
    var server = try t.io.concurrent(servePages, .{ &listener, protocol, key, pages, &finished });
    defer _ = server.cancel(t.io) catch {};
    var base_buffer: [64]u8 = undefined;
    const url_base = try std.fmt.bufPrint(&base_buffer, "http://localhost:{d}/router/v1/proxy/", .{listener.socket.address.getPort()});
    const url = try provider.modelsUrl(t.allocator, url_base, protocol);
    defer t.allocator.free(url);
    var cancel: base.CancelToken = .{};
    cancel.setTimeout(t.io, 5000);
    const result = provider.discover(t.allocator, t.io, url, protocol, key, &cancel);
    if (result) |models| {
        defer provider.freeModels(t.allocator, models);
        switch (expected) {
            .models => |ids| {
                try t.expectEqual(ids.len, models.len);
                for (ids, models) |id, actual| try t.expectEqualStrings(id, actual);
            },
            .failure => |err| try t.expectError(err, result),
        }
    } else |err| switch (expected) {
        .models => return err,
        .failure => |wanted| try t.expectEqual(wanted, err),
    }
    try finished.waitTimeout(t.io, .{ .deadline = .fromNow(t.io, .{ .raw = .fromMilliseconds(2000), .clock = .awake }) });
    try server.await(t.io);
}

test "Responses discovery appends /models and sends a Bearer header" {
    try expectDiscovery(.openai_responses, fake_key, &.{.{
        .target = endpoint,
        .body = "{\"data\":[{\"id\":\"response-model\"}]}",
    }}, .{ .models = &.{"response-model"} });
}

test "Anthropic discovery uses version and key headers and escapes each cursor on the same route" {
    try expectDiscovery(.anthropic_messages, fake_key, &.{
        .{ .target = endpoint, .body =
        \\{"data":[{"id":"first","display_name":"Synthetic"},{"id":"second"}],"has_more":true,"last_id":"café /?:&=+#%"}
        },
        .{ .target = endpoint ++ "?after_id=caf%C3%A9%20%2F%3F%3A%26%3D%2B%23%25", .body =
        \\{"data":[{"id":"second"},{"id":"third"}],"has_more":true,"last_id":"next-._~"}
        },
        .{ .target = endpoint ++ "?after_id=next-._~", .body =
        \\{"data":[{"id":"first"},{"id":"fourth"}],"has_more":false,"last_id":"fourth"}
        },
    }, .{ .models = &.{ "first", "second", "third", "fourth" } });
}

test "anonymous Anthropic discovery sends the version without a credential" {
    try expectDiscovery(.anthropic_messages, "", &.{.{
        .target = endpoint,
        .body = "{\"data\":[],\"has_more\":false,\"last_id\":null}",
    }}, .{ .models = &.{} });
}

test "Anthropic discovery rejects missing or invalid continuation cursors" {
    const cursor: [257]u8 = @splat('x');
    var body_buffer: [384]u8 = undefined;
    const oversized = try std.fmt.bufPrint(&body_buffer, "{{\"data\":[{{\"id\":\"first\"}}],\"has_more\":true,\"last_id\":\"{s}\"}}", .{&cursor});
    const bodies = [_][]const u8{
        "{\"data\":[{\"id\":\"first\"}],\"has_more\":true}",
        "{\"data\":[{\"id\":\"first\"}],\"has_more\":true,\"last_id\":\"\"}",
        oversized,
        "{\"data\":[{\"id\":\"first\"}],\"has_more\":true,\"last_id\":\"invalid\\nheader\"}",
        "{\"data\":[],\"has_more\":true,\"last_id\":\"next\"}",
    };
    for (bodies) |body| {
        try expectDiscovery(.anthropic_messages, fake_key, &.{.{ .target = endpoint, .body = body }}, .{
            .failure = error.InvalidProviderResponse,
        });
    }
}

test "Anthropic discovery rejects cursor cycles instead of returning partial models" {
    const page_a = "{\"data\":[{\"id\":\"first\"}],\"has_more\":true,\"last_id\":\"cursor-a\"}";
    const page_b = "{\"data\":[{\"id\":\"second\"}],\"has_more\":true,\"last_id\":\"cursor-b\"}";
    try expectDiscovery(.anthropic_messages, fake_key, &.{
        .{ .target = endpoint, .body = page_a },
        .{ .target = endpoint ++ "?after_id=cursor-a", .body = page_b },
        .{ .target = endpoint ++ "?after_id=cursor-b", .body = page_a },
    }, .{ .failure = error.InvalidProviderResponse });
}

test "Anthropic discovery rejects redirects on continuation pages" {
    try expectDiscovery(.anthropic_messages, fake_key, &.{
        .{ .target = endpoint, .body = "{\"data\":[{\"id\":\"first\"}],\"has_more\":true,\"last_id\":\"next\"}" },
        .{
            .target = endpoint ++ "?after_id=next",
            .body = "",
            .status = .found,
            .headers = &.{.{ .name = "Location", .value = "ftp://127.0.0.1/unexpected" }},
        },
    }, .{ .failure = error.ProviderRedirectRejected });
}

test "only internal pagination may add a query to model discovery" {
    const cancel: base.CancelToken = .{};
    for ([_]provider.Protocol{ .openai_chat, .openai_responses, .anthropic_messages }) |protocol| {
        for ([_][]const u8{ "http://127.0.0.1:1/v1/models?after_id=user-supplied", "http://127.0.0.1:1/v1/models?" }) |url| {
            try t.expectError(error.InvalidProviderUrl, provider.modelsUrl(t.allocator, url, protocol));
            try t.expectError(error.InvalidProviderUrl, provider.discover(t.allocator, t.io, url, protocol, fake_key, &cancel));
        }
    }
}
