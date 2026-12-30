//! One provider POST per call. No implicit configuration, retries or tool execution.
const std = @import("std");
const wire = @import("transport.zig");
const api = @import("types.zig");
const request = @import("chat/request.zig");
const Decoder = @import("chat/response.zig").Decoder;
pub const Protocol = api.Protocol;
pub const Citation = api.Citation;
pub const Transport = wire.Transport;
pub const Post = wire.Post;
pub const BodySink = wire.BodySink;
pub const Target = api.Target;
pub const Message = api.Message;
pub const Image = api.Image;
pub const Tool = api.Tool;
pub const Call = api.Call;
pub const Request = api.Request;
pub const Response = api.Response;
pub const Error = api.Error;
pub const EventSink = api.EventSink;
pub const CancelToken = api.CancelToken;

/// Run off the UI thread with a thread-safe allocator and cancellable I/O.
pub const Client = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    transport: Transport = wire.send,

    /// Return one owned final answer. All inputs remain borrowed until return.
    pub fn complete(self: Client, req: Request) Error!Response {
        return self.send(req, null);
    }

    /// Report provisional text only. Replace the draft with the owned result on success.
    pub fn stream(self: Client, req: Request, sink: EventSink) Error!Response {
        return self.send(req, sink);
    }

    fn send(self: Client, req: Request, sink: ?EventSink) Error!Response {
        if (req.http_status) |out| out.* = null;
        const a = self.allocator;
        var budget: CancelToken = .{};
        budget.setTimeout(self.io, req.timeout_ms);
        try req.cancel.check(self.io);
        try budget.check(self.io);
        const url = try request.endpoint(a, req.target.base_url, req.target.protocol);
        defer a.free(url);
        const body = try request.encode(a, req, sink != null);
        defer a.free(body);
        var decoder = Decoder.init(a, self.io, req.cancel, &budget, sink);
        defer decoder.deinit();
        decoder.protocol = req.target.protocol;
        try req.cancel.check(self.io);
        const deadline = @min(budget.deadline_ns.?, req.cancel.deadline_ns orelse budget.deadline_ns.?);
        const left = deadline - std.Io.Timestamp.now(self.io, .awake).nanoseconds;
        if (left <= 0) return error.Timeout;
        const ms = std.time.ns_per_ms;
        const status = self.transport(a, self.io, .{
            .protocol = req.target.protocol,
            .url = url,
            .body = body,
            .key = req.target.key,
            .streaming = sink != null,
            .cancel = req.cancel,
            .timeout_ms = @intCast(@divTrunc(left + ms - 1, ms)),
        }, .{ .ptr = &decoder, .on_chunk = Decoder.chunk }) catch |err|
            return decoder.failure orelse err;
        if (req.http_status) |out| out.* = status;
        if (decoder.failure) |err| return err;
        switch (status) {
            200...299 => {},
            300...399 => return error.RedirectRejected,
            401, 403 => return error.Unauthorized,
            429 => return error.RateLimited,
            else => return error.ProviderFailed,
        }
        var response = try decoder.finish();
        errdefer response.deinit();
        if (response.calls.len != 0 and req.tools.len == 0) return error.InvalidResponse;
        return response;
    }
};

test {
    _ = @import("chat/tests.zig");
    _ = @import("chat/native_tests.zig");
}
