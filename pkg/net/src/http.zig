//! Cancellable HTTP streams and direct, single-origin system transport.
const std = @import("std");
const base = @import("zigui_base");
const Io = std.Io;
const Client = std.http.Client;
const Allocator = std.mem.Allocator;
const eql = std.ascii.eqlIgnoreCase;

/// Request header. By default all caller-supplied headers are private to the original origin.
/// Enable forwarding only for public values; standard credential headers never cross origins.
pub const Header = struct {
    name: []const u8,
    value: []const u8,
    forward_cross_origin: bool = false,
};

/// Request inputs borrowed until `stream` returns. Set any token deadline before calling.
pub const Request = struct {
    method: std.http.Method = .GET,
    url: []const u8,
    headers: []const Header = &.{},
    body: ?[]const u8 = null,
    /// Whole-operation budget, across redirects; null defers to the token deadline, if any.
    timeout_ms: ?u32 = null,
    cancel: *const base.CancelToken,
    follow_redirects: bool = true,
    /// Return the final non-2xx status without passing its body to the chunk sink.
    status_only_errors: bool = false,
};

/// Synchronous chunk consumer, invoked serially on a worker or the direct caller.
/// Bytes are valid only during the callback. Callbacks must return promptly (no preemption).
pub const ChunkSink = struct {
    ptr: *anyopaque,
    on_chunk: *const fn (*anyopaque, []const u8) Action,

    /// `stop` terminates the stream with `error.StreamStopped`, not success.
    pub const Action = enum { more, stop };
};

/// Redirect errors describe rejected locations or replay policy. HTTP status codes, including
/// HTTP errors, are returned as values; `ReadFailed` and `WriteFailed` describe transport I/O.
pub const Error = Client.RequestError || Client.Request.ReceiveHeadError ||
    std.http.Reader.BodyError || Io.ConcurrentError || error{
    Timeout,
    InvalidUrl,
    InvalidHeader,
    UnsupportedMethod,
    HttpsDowngrade,
    CrossOriginReplay,
    HttpBodyTruncated,
    StreamStopped,
};

const max_redirects = 5;
const max_url_bytes = 8192;

/// Single-origin GET or POST on a background worker. Never follows redirects or
/// delivers non-2xx bodies, regardless of the general-purpose stream flags.
/// Credentials require HTTPS or a literal IPv4 loopback URL. On Windows the sink
/// runs on this thread; WinHTTP callbacks only publish I/O results.
pub fn streamDirect(
    gpa: Allocator,
    io: Io,
    req: Request,
    sink: ChunkSink,
) Error!std.http.Status {
    const deadline = Deadline.init(io, req);
    try deadline.check();
    if (req.method != .POST and (req.method != .GET or req.body != null))
        return error.UnsupportedMethod;
    try validateUrlBytes(req.url);
    var uri = std.Uri.parse(req.url) catch return error.InvalidUrl;
    const origin = try Origin.fromUri(&uri);
    if (uri.fragment != null) return error.InvalidUrl;
    Io.net.HostName.validate(origin.host) catch return error.InvalidUrl;
    if (!origin.https) {
        const ip = Io.net.Ip4Address.parse(origin.host, 0) catch return error.InvalidUrl;
        if (ip.bytes[0] != 127) return error.InvalidUrl;
    }
    if (comptime @import("builtin").os.tag == .windows) {
        for (req.headers) |header| try validateHeader(header);
        const target_len = uri.path.percent_encoded.len +
            (if (uri.query) |q| 1 + q.percent_encoded.len else 0);
        return @import("platform/windows/winhttp_api.zig").transfer(
            io,
            req,
            sink,
            origin.host,
            origin.port,
            origin.https,
            req.url[req.url.len - target_len ..],
            .{ .deadline_ns = deadline.ns },
        );
    }
    var direct = req;
    direct.follow_redirects = false;
    direct.status_only_errors = true;
    return stream(gpa, io, direct, sink);
}

/// Run from a background worker using an `io` that supports concurrent, cancellable networking
/// (e.g. `std.Io.Threaded`). The allocator must be thread-safe. Streams decoded HTTP framing as
/// nonempty chunks of arbitrary boundaries; requests identity encoding. Returns the final status.
/// On cancellation or deadline expiry, interrupt pending I/O and close the connection before
/// returning. Does not retry transport errors or forward a request body to a new origin.
pub fn stream(gpa: Allocator, io: Io, req: Request, sink: ChunkSink) Error!std.http.Status {
    const deadline = Deadline.init(io, req);
    try deadline.check();
    var finished: Io.Event = .unset;
    var future = try io.concurrent(run, .{ gpa, deadline, req, sink, &finished });
    while (!finished.isSet()) {
        deadline.check() catch |reason| return interrupt(&future, io, reason);
        // CancelToken is an atomic flag, not an Io event. Check it between short waits.
        finished.waitTimeout(io, .{
            .deadline = .fromNow(io, .{ .raw = .fromMilliseconds(5), .clock = .awake }),
        }) catch |err| switch (err) {
            error.Timeout => continue,
            error.Canceled => return interrupt(&future, io, error.Canceled),
        };
    }
    return future.await(io);
}

fn interrupt(
    future: *Io.Future(Error!std.http.Status),
    io: Io,
    reason: base.CancelToken.Error,
) Error!std.http.Status {
    // The task owns the socket. Interrupt its syscall rather than racing close against read.
    // If it already failed independently, preserve that failure instead of masking it.
    return future.cancel(io) catch |err| switch (err) {
        error.Canceled => reason,
        else => |e| e,
    };
}

const Deadline = struct {
    io: Io,
    token: *const base.CancelToken,
    ns: ?i96,

    fn init(io: Io, req: Request) Deadline {
        return .{
            .io = io,
            .token = req.cancel,
            .ns = if (req.timeout_ms) |ms| now(io) + @as(i96, ms) * std.time.ns_per_ms else null,
        };
    }

    fn check(self: Deadline) base.CancelToken.Error!void {
        try self.token.check(self.io);
        if (self.ns) |end| if (now(self.io) >= end) return error.Timeout;
    }

    fn now(io: Io) i96 {
        return Io.Timestamp.now(io, .awake).nanoseconds;
    }
};

fn run(
    gpa: Allocator,
    deadline: Deadline,
    req: Request,
    sink: ChunkSink,
    finished: *Io.Event,
) Error!std.http.Status {
    const io = deadline.io;
    defer finished.set(io);
    if (req.method == .CONNECT or (req.body != null and !req.method.requestHasBody()))
        return error.UnsupportedMethod;
    try validateUrlBytes(req.url);
    var uri = std.Uri.parse(req.url) catch return error.InvalidUrl;
    var origin = try Origin.fromUri(&uri);
    for (req.headers) |header| try validateHeader(header);

    const headers = try gpa.alloc(std.http.Header, req.headers.len);
    defer gpa.free(headers);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var client: Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();

    var body = req.body;
    var method = req.method;
    var cross_origin = false;
    var discarded_body = false;
    for (0..max_redirects + 1) |hop| {
        try deadline.check();
        var count: usize = 0;
        for (req.headers) |header| {
            if (cross_origin and (!header.forward_cross_origin or credential(header.name)))
                continue;
            if (discarded_body and std.ascii.startsWithIgnoreCase(header.name, "content-"))
                continue;
            headers[count] = .{ .name = header.name, .value = header.value };
            count += 1;
        }
        var request = try client.request(method, uri, .{
            .redirect_behavior = .unhandled,
            .keep_alive = false,
            .extra_headers = headers[0..count],
            .headers = .{ .authorization = .omit, .accept_encoding = .{ .override = "identity" } },
        });
        defer {
            // Do not drain a stalled body on return, including a redirect response body.
            request.connection.?.closing = true;
            request.deinit();
        }
        request.accept_encoding = @splat(false);
        request.accept_encoding[@backingInt(std.http.ContentEncoding.identity)] = true;
        try send(&request, body);
        var response = try receiveHead(&request, deadline);
        const status = response.head.status;
        switch (status) {
            .moved_permanently, .found, .see_other, .temporary_redirect, .permanent_redirect => {
                if (!req.follow_redirects) return status;
                if (hop == max_redirects) return error.TooManyHttpRedirects;
                const location = response.head.location orelse
                    return error.HttpRedirectLocationMissing;
                if (location.len == 0) return error.HttpRedirectLocationMissing;
                const next_uri, const next_origin = try resolve(arena.allocator(), uri, location);
                const changed_origin = try origin.changed(next_origin);
                if ((status == .see_other and method != .HEAD) or
                    ((status == .moved_permanently or status == .found) and method == .POST))
                {
                    method = .GET;
                    body = null;
                    discarded_body = true;
                }
                if (changed_origin and (body != null or !method.safe()))
                    return error.CrossOriginReplay;
                cross_origin = cross_origin or changed_origin;
                uri = next_uri;
                origin = next_origin;
            },
            else => {
                if (req.status_only_errors and status.class() != .success) return status;
                if (method != .HEAD and status != .no_content and status != .not_modified)
                    try readBody(&response, deadline, sink);
                try deadline.check();
                return status;
            },
        }
    }
    unreachable; // Every final response returns, including a redirect on the last hop.
}

fn send(request: *Client.Request, body: ?[]const u8) (Io.Writer.Error || Io.Cancelable)!void {
    sendUnmapped(request, body) catch |err| {
        if (ioCanceled(request)) return error.Canceled;
        return err;
    };
}

fn sendUnmapped(request: *Client.Request, body: ?[]const u8) Io.Writer.Error!void {
    if (body) |bytes| {
        request.transfer_encoding = .{ .content_length = bytes.len };
        var writer = try request.sendBodyUnflushed(&.{});
        try writer.writer.writeAll(bytes);
        try writer.endUnflushed();
        try request.connection.?.flush();
    } else {
        try request.sendBodiless();
    }
}

fn receiveHead(request: *Client.Request, deadline: Deadline) Error!Client.Response {
    // Also consume 1xx responses besides 100 (handled by std.http). Never enter an upgrade.
    while (true) {
        try deadline.check();
        const response = request.receiveHead(&.{}) catch |err| {
            if (err == error.ReadFailed and ioCanceled(request)) return error.Canceled;
            return err;
        };
        if (response.head.status == .switching_protocols) return error.HttpHeadersInvalid;
        if (response.head.status.class() != .informational) return response;
    }
}

fn readBody(response: *Client.Response, deadline: Deadline, sink: ChunkSink) Error!void {
    const reader = response.reader(&.{});
    var bytes: [8192]u8 = undefined;
    while (true) {
        try deadline.check();
        // A short read is useful immediately, including bytes already buffered with the head.
        var writer: Io.Writer = .fixed(&bytes);
        const n = reader.stream(&writer, .limited(bytes.len)) catch |err| switch (err) {
            error.EndOfStream => {
                if (response.request.reader.state == .body_remaining_content_length)
                    return error.HttpBodyTruncated;
                return;
            },
            error.ReadFailed => {
                if (response.bodyErr()) |body_err| return body_err;
                if (ioCanceled(response.request)) return error.Canceled;
                return error.ReadFailed;
            },
            error.WriteFailed => |e| return e,
        };
        if (n == 0) continue;
        try deadline.check();
        if (sink.on_chunk(sink.ptr, bytes[0..n]) == .stop) return error.StreamStopped;
    }
}

fn ioCanceled(request: *const Client.Request) bool {
    const conn = request.connection.?;
    if (conn.stream_reader.err) |err| if (err == error.Canceled) return true;
    if (conn.stream_writer.err) |err| if (err == error.Canceled) return true;
    return false;
}

const Origin = struct {
    https: bool,
    host: []const u8,
    port: u16,

    fn fromUri(uri: *std.Uri) Error!Origin {
        const https = eql(uri.scheme, "https");
        if (!https and !eql(uri.scheme, "http")) return error.UnsupportedUriScheme;
        if (https and Client.disable_tls) return error.UnsupportedUriScheme;
        uri.scheme = if (https) "https" else "http";
        if (uri.user != null or uri.password != null) return error.InvalidUrl;
        const host = uri.host orelse return error.UriMissingHost;
        // Compare the on-wire host, not a DNS result or a domain suffix. Alternate spellings
        // conservatively count as new origins.
        const port = uri.port orelse @as(u16, if (https) 443 else 80);
        if (port == 0) return error.InvalidUrl;
        return .{ .https = https, .host = host.percent_encoded, .port = port };
    }

    fn changed(self: Origin, next: Origin) error{HttpsDowngrade}!bool {
        if (self.https and !next.https) return error.HttpsDowngrade;
        return self.https != next.https or self.port != next.port or !eql(self.host, next.host);
    }
};

fn resolve(
    arena: Allocator,
    base_uri: std.Uri,
    location: []const u8,
) Error!struct { std.Uri, Origin } {
    if (location.len > max_url_bytes) return error.HttpRedirectLocationOversize;
    validateUrlBytes(location) catch return error.HttpRedirectLocationInvalid;
    const merge_capacity = base_uri.path.percent_encoded.len + location.len + 1;
    var buf = try arena.alloc(u8, location.len + merge_capacity);
    @memcpy(buf[0..location.len], location);
    var next = std.Uri.resolveInPlace(base_uri, location.len, &buf) catch
        return error.HttpRedirectLocationInvalid;
    const origin = try Origin.fromUri(&next);
    return .{ next, origin };
}

fn validateUrlBytes(url: []const u8) error{InvalidUrl}!void {
    if (url.len > max_url_bytes) return error.InvalidUrl;
    for (url) |c| if (c <= ' ' or c >= 0x7f or c == '\\') return error.InvalidUrl;
}

fn validateHeader(header: Header) error{InvalidHeader}!void {
    if (header.name.len == 0) return error.InvalidHeader;
    for (header.name) |c| {
        if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "!#$%&'*+-.^_`|~", c) == null)
            return error.InvalidHeader;
    }
    for (header.value) |c| if ((c < ' ' and c != '\t') or c == 0x7f) return error.InvalidHeader;
    // These headers belong to the HTTP framing and connection code.
    for ([_][]const u8{
        "host", "content-length", "transfer-encoding", "connection", "upgrade", "accept-encoding",
    }) |name| if (eql(header.name, name)) return error.InvalidHeader;
}

fn credential(name: []const u8) bool {
    for ([_][]const u8{ "authorization", "proxy-authorization", "cookie", "cookie2" }) |known| {
        if (eql(name, known)) return true;
    }
    return false;
}

test "origins compare scheme, host and effective port, and forbid HTTPS downgrade" {
    const testing = std.testing;
    const http: Origin = .{ .https = false, .host = "test.invalid", .port = 80 };
    var next = http;
    next.host = "TEST.invalid";
    try testing.expect(!(try http.changed(next)));
    next.port = 81;
    try testing.expect(try http.changed(next));
    next = http;
    next.host = "sub.test.invalid";
    try testing.expect(try http.changed(next));
    next = http;
    next.https = true;
    try testing.expect(try http.changed(next));
    try testing.expectError(error.HttpsDowngrade, next.changed(http));
}
