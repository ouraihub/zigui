const std = @import("std");
const testing = std.testing;
const ui = @import("zigui_ui");
const portico = @import("portico");
const app = @import("app");

const Fixture = portico.testing.TestApp(app.Server);

test "UI: a click emits one intent and the next frame shows its committed count" {
    var fixture: Fixture = undefined;
    try fixture.init(testing.allocator, app.options, .{});
    defer fixture.deinit();
    var session = app.Session.init(&fixture.app);
    var t = try ui.Tester.init(testing.allocator, .{ .size = app.size });
    defer t.deinit();
    t.frame(session.screen.view());
    try t.expectText("0 of 3 reserved");
    try t.click("Reserve");
    try testing.expectEqual(0, session.service.count());
    session.dispatch();
    session.dispatch();
    session.refresh();
    t.frame(session.screen.view());
    try t.expectText("1 of 3 reserved");
    var read = try fixture.client.get("/seats");
    defer read.deinit();
    try testing.expectEqual(200, read.status);
    try testing.expectEqualStrings("{\"reserved\":1,\"capacity\":3}", read.body);
}

test "HTTP: a Portico reservation updates an already open zigui panel" {
    var fixture: Fixture = undefined;
    try fixture.init(testing.allocator, app.options, .{});
    defer fixture.deinit();
    var session = app.Session.init(&fixture.app);
    var t = try ui.Tester.init(testing.allocator, .{ .size = app.size });
    defer t.deinit();
    t.frame(session.screen.view());
    try t.click("Release");
    session.dispatch();
    session.refresh();
    t.frame(session.screen.view());
    try t.expectText("No seats to release.");
    var reply = try fixture.client.post("/seats/reserve", "");
    defer reply.deinit();
    try testing.expectEqual(200, reply.status);
    try testing.expectEqualStrings("{\"reserved\":1,\"capacity\":3}", reply.body);
    // Simulate an HTTP update observed between the failed release and the next frame.
    session.screen.reserved = session.service.count();
    session.refresh();
    t.frame(session.screen.view());
    try t.expectText("1 of 3 reserved");
    try testing.expect(!t.has("No seats to release."));
}

test "shutdown: discard a pending action, close the actual listener and reject restart" {
    var fixture: Fixture = undefined;
    try fixture.init(testing.allocator, app.options, .{});
    defer fixture.deinit();
    try fixture.app.start();
    var session = app.Session.init(&fixture.app);
    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", session.screen.port);
    session.screen.pending = .reserve;
    session.stop();
    session.stop();
    session.dispatch();
    try testing.expectEqual(0, session.service.count());
    try testing.expectError(error.AlreadyStopped, fixture.app.start());
    const io = fixture.threaded.io();
    if (addr.connect(io, .{ .mode = .stream })) |stream| {
        stream.close(io);
        return error.ListenerStillOpen;
    } else |err| try testing.expectEqual(error.ConnectionRefused, err);
}

test "failure: capacity conflicts are visible on both surfaces; release permits retry" {
    var fixture: Fixture = undefined;
    try fixture.init(testing.allocator, app.options, .{});
    defer fixture.deinit();
    var session = app.Session.init(&fixture.app);
    var t = try ui.Tester.init(testing.allocator, .{ .size = app.size });
    defer t.deinit();
    for (0..3) |_| {
        var ok = try fixture.client.post("/seats/reserve", "");
        defer ok.deinit();
        try testing.expectEqual(200, ok.status);
    }
    var full = try fixture.client.post("/seats/reserve", "");
    defer full.deinit();
    try testing.expectEqual(409, full.status);
    session.refresh();
    t.frame(session.screen.view());
    try t.click("Reserve");
    session.dispatch();
    session.refresh();
    t.frame(session.screen.view());
    try t.expectText("3 of 3 reserved");
    try t.expectText("Full. Release a seat to try again.");
    try t.click("Release");
    session.dispatch();
    session.refresh();
    t.frame(session.screen.view());
    try t.expectText("2 of 3 reserved");
    try testing.expect(!t.has("Full. Release a seat to try again."));
    var retry = try fixture.client.post("/seats/reserve", "");
    defer retry.deinit();
    try testing.expectEqual(200, retry.status);
    try testing.expectEqualStrings("{\"reserved\":3,\"capacity\":3}", retry.body);
}
