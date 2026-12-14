const std = @import("std");
const ui = @import("zigui_ui");
const seats = @import("seats.zig");
const panel = @import("panel.zig");

pub const Server = @import("http.zig").Server;
pub const size = panel.size;
pub const options: @import("portico").Options = .{
    .host = "127.0.0.1",
    .port = 0,
    .drain_timeout_ms = 500,
};

/// Borrows the server's DI-owned service until the window closes.
pub const Session = struct {
    server: *Server,
    service: *seats.Seats,
    screen: panel.Panel,

    pub fn init(server: *Server) Session {
        const service = server.container().get(seats.Seats);
        return .{
            .server = server,
            .service = service,
            .screen = .{ .port = server.port(), .reserved = service.count() },
        };
    }

    pub fn stop(self: *Session) void {
        self.screen.pending = null;
        self.server.stop();
    }

    pub fn refresh(self: *Session) void {
        const current = self.service.count();
        if (self.screen.failure) |err| {
            if (current != boundary(err)) self.screen.failure = null;
        }
        self.screen.reserved = current;
    }

    fn boundary(err: seats.Failure) u32 {
        return switch (err) {
            error.Empty => 0,
            error.Full => seats.capacity,
        };
    }

    pub fn dispatch(self: *Session) void {
        const intent = self.screen.pending orelse return;
        self.screen.pending = null;
        self.screen.failure = null;
        self.screen.reserved = self.service.apply(intent) catch |err| {
            // Pair the error with the count observed by apply, not a later HTTP update.
            self.screen.reserved = boundary(err);
            self.screen.failure = err;
            return;
        };
    }
};

const Host = struct {
    window: ui.platform.Window,
    session: Session,

    fn before(ptr: *anyopaque) void {
        const self: *Host = @ptrCast(@alignCast(ptr));
        self.session.refresh();
    }

    fn after(ptr: *anyopaque) void {
        const self: *Host = @ptrCast(@alignCast(ptr));
        const pending = self.session.screen.pending != null;
        self.session.dispatch();
        // No native handles in server workers. Sample external changes on the UI thread.
        self.window.requestFrameAfter(if (pending) 1 else 250);
    }
};

pub fn main(init: std.process.Init) !void {
    var server = try Server.init(init, options);
    defer server.deinit();
    try server.start();
    var host: Host = .{ .session = Session.init(&server), .window = undefined };
    defer host.session.stop();

    var text = try ui.platform.DirectWriteText.init(init.gpa, .{});
    defer text.deinit();
    try host.window.init(init.gpa, text.system(), host.session.screen.view(), .{
        .title = "Workshop seats | zigui + Portico",
        .size = size,
        .io = init.io,
        .frame_hooks = .{ .ptr = &host, .before = Host.before, .after = Host.after },
    });
    defer host.window.deinit();
    host.window.frame();
    host.window.run();
}
