//! Headless Forma HTTP service: bind the listener and run a bounded worker pool.

const std = @import("std");
const http = @import("server_http.zig");
const Response = @import("ServerResponse.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const net = Io.net;
const StreamQueue = Io.Queue(net.Stream);
const max_workers = 64;
const usage =
    \\forma-server 0.4.2 — headless Forma HTTP service
    \\Usage: forma-server [--bind 127.0.0.1:8080] [--workers 4]
    \\  -b, --bind ADDRESS     Override FORMA_BIND (default 127.0.0.1:8080)
    \\  -w, --workers N       Override FORMA_WORKERS
    \\  -h, --help            Show this help
    \\Endpoints:
    \\  GET  /health
    \\  GET  /spec[?gbnf=1|dialect=compact]
    \\  POST /v1/eval
    \\  POST /v1/process
    \\
;

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

const Config = struct {
    bind: []const u8,
    workers: usize,

    fn parse(args: []const [:0]const u8, env: *const std.process.Environ.Map) ?Config {
        const default = std.math.clamp(std.Thread.getCpuCount() catch 4, 1, 8);
        var cfg: Config = .{
            .bind = env.get("FORMA_BIND") orelse "127.0.0.1:8080",
            .workers = parseWorkers(env.get("FORMA_WORKERS") orelse "", default),
        };
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            if (eq(args[i], "--help") or eq(args[i], "-h")) return null;
            if (i + 1 == args.len) continue;
            if (eq(args[i], "--bind") or eq(args[i], "-b")) {
                i += 1;
                cfg.bind = args[i];
            } else if (eq(args[i], "--workers") or eq(args[i], "-w")) {
                i += 1;
                cfg.workers = parseWorkers(args[i], default);
            }
        }
        return cfg;
    }

    fn parseWorkers(s: []const u8, default: usize) usize {
        return std.math.clamp(std.fmt.parseInt(usize, s, 10) catch default, 1, max_workers);
    }
};

fn listen(io: Io, address: []const u8) !net.Server {
    const options: net.IpAddress.ListenOptions = .{
        .reuse_address = @import("builtin").os.tag != .windows,
    };
    const sep = std.mem.lastIndexOfScalar(u8, address, ':') orelse return error.MissingPort;
    if (net.IpAddress.parseLiteral(address)) |ip| return ip.listen(io, options) else |_| {}
    const port = try std.fmt.parseInt(u16, address[sep + 1 ..], 10);
    const host = address[0..sep];
    if (host.len > 2 and host[0] == '[' and host[host.len - 1] == ']') {
        const ip = try net.IpAddress.resolve(io, host[1 .. host.len - 1], port);
        return ip.listen(io, options);
    }
    const name = try net.HostName.init(host);
    var results: [16]net.HostName.LookupResult = undefined;
    var resolved: Io.Queue(net.HostName.LookupResult) = .init(&results);
    try name.lookup(io, &resolved, .{ .port = port });
    var last_err: net.IpAddress.ListenError = error.AddressUnavailable;
    while (resolved.getOne(io)) |entry| {
        if (entry == .address) return entry.address.listen(io, options) catch |err| {
            last_err = err;
            continue;
        };
    } else |err| switch (err) {
        error.Closed => return last_err,
        error.Canceled => return err,
    }
}

/// Run until binding, accepting or scheduling a connection fails.
pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const cfg = Config.parse(args[1..], init.environ_map) orelse
        return Io.File.stdout().writeStreamingAll(io, usage);
    var server = listen(io, cfg.bind) catch |err| {
        std.debug.print("ERR: failed to bind {s}: {s}\n", .{ cfg.bind, @errorName(err) });
        return err;
    };
    defer server.deinit(io);

    var slots: [max_workers * 8]net.Stream = undefined;
    var queue: StreamQueue = .init(slots[0 .. cfg.workers * 8]);
    var pool: Io.Group = .init;
    defer {
        queue.close(io);
        pool.cancel(io);
        var pending: [1]net.Stream = undefined;
        while ((queue.getUncancelable(io, &pending, 0) catch 0) == 1) pending[0].close(io);
    }
    for (0..cfg.workers) |_|
        try pool.concurrent(io, worker, .{ io, init.gpa, &queue, cfg.workers });
    std.debug.print("forma-server {s} listening on http://{f} (workers={d})\n", .{
        http.version, server.socket.address, cfg.workers,
    });
    while (true) {
        const stream = server.accept(io) catch |err| switch (err) {
            error.ConnectionAborted, error.BlockedByFirewall => continue,
            else => return err,
        };
        const n = queue.put(io, &.{stream}, 0) catch |err| {
            stream.close(io);
            return err;
        };
        if (n == 0) {
            defer stream.close(io);
            // Do not let a rejected connection delay the accept loop indefinitely.
            var buf: [512]u8 = undefined;
            var output = stream.writer(io, &buf);
            var timeout = Io.concurrent(io, expire, .{ io, stream }) catch continue;
            defer timeout.cancel(io);
            const busy: Response = .{
                .status = .service_unavailable,
                .body = "{\"error\":\"worker queue saturated\"}",
            };
            busy.send(&output.interface) catch continue;
        }
    }
}

fn worker(
    io: Io,
    allocator: Allocator,
    queue: *StreamQueue,
    workers: usize,
) Io.Cancelable!void {
    while (true) {
        const stream = queue.getOne(io) catch |err| switch (err) {
            error.Closed => return,
            error.Canceled => return error.Canceled,
        };
        defer stream.close(io);
        var timeout = Io.concurrent(io, expire, .{ io, stream }) catch continue;
        defer timeout.cancel(io);
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        var read_buf: [16 << 10]u8 = undefined;
        var write_buf: [4096]u8 = undefined;
        var input = stream.reader(io, &read_buf);
        var output = stream.writer(io, &write_buf);
        const response = http.handleConnection(
            arena.allocator(),
            allocator,
            io,
            workers,
            &input.interface,
            &output.interface,
            &timeout,
        ) catch Response.internal_error;
        timeout.cancel(io);
        if ((input.err orelse error.Unexpected) == error.Canceled or
            (output.err orelse error.Unexpected) == error.Canceled) return error.Canceled;
        if (response) |resp| {
            defer resp.deinit();
            var write_timeout = Io.concurrent(io, expire, .{ io, stream }) catch continue;
            defer write_timeout.cancel(io);
            // A failed write ends this connection; propagate pool cancellation below.
            resp.send(&output.interface) catch |err| switch (err) {
                error.WriteFailed => {},
            };
            if ((output.err orelse error.Unexpected) == error.Canceled) return error.Canceled;
        }
        try io.checkCancel();
    }
}

fn expire(io: Io, stream: net.Stream) void {
    io.sleep(.fromSeconds(15), .awake) catch return;
    // The peer may already have closed the stream.
    stream.shutdown(io, .both) catch return;
}

test {
    _ = @import("server_test.zig");
}
