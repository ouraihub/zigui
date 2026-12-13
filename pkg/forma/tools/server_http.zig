//! HTTP framing, request limits and routing. Release the read timeout before executing code.

const std = @import("std");
const lang = @import("zigui_forma_lang");
const handlers = @import("server_handlers.zig");
const Response = @import("ServerResponse.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

/// Service version used by both the listener banner and the health endpoint.
pub const version = "0.4.2";
const max_body = 16 << 20;

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

const malformed: Response = .{
    .status = .bad_request,
    .body = "{\"error\":\"malformed HTTP request\"}",
};

/// Read at most one request. A null result closes the connection without a reply.
/// Keep scratch alive through send and release any owned body with Response.deinit.
pub fn handleConnection(
    scratch: Allocator,
    gpa: Allocator,
    io: Io,
    workers: usize,
    in: *Io.Reader,
    out: *Io.Writer,
    timeout: ?*Io.Future(void),
) (handlers.Error || error{MissingSpec})!?Response {
    var server: std.http.Server = .init(in, out);
    var req = server.receiveHead() catch |err| return switch (err) {
        error.HttpConnectionClosing, error.ReadFailed => null,
        error.HttpHeadersOversize => .{
            .status = .request_header_fields_too_large,
            .body = "{\"error\":\"HTTP headers too large\"}",
        },
        else => malformed,
    };
    var lines = std.mem.splitSequence(u8, req.head_buffer, "\r\n");
    _ = lines.first();
    var count: usize = 0;
    while (lines.next()) |line| {
        if (line.len == 0) break;
        if (std.mem.indexOfScalar(u8, line, ':') == null) return malformed;
        count += 1;
        if (count > 64) return .{
            .status = .request_header_fields_too_large,
            .body = "{\"error\":\"too many headers\"}",
        };
    }
    const len = req.head.content_length orelse 0;
    if (len > max_body) return .{
        .status = .payload_too_large,
        .body = "{\"error\":\"payload exceeds 16777216 bytes\"}",
    };
    if (req.head.transfer_encoding != .none or req.head.transfer_compression != .identity)
        return .{
            .status = .bad_request,
            .body = "{\"error\":\"unsupported request encoding\"}",
        };
    const target = req.head.target;
    if (!std.unicode.utf8ValidateSlice(target)) return malformed;
    const method = req.head.method;
    if (method == .GET) {
        if (eq(target, "/health")) return try Response.json(scratch, .ok, .{
            .status = "ok",
            .version = version,
            .workers = workers,
        });
        var query = std.mem.splitScalar(u8, target, '?');
        if (eq(query.first(), "/spec")) {
            var dialect: lang.Dialect = .pipe;
            var gbnf = false;
            var params = std.mem.splitScalar(u8, query.rest(), '&');
            while (params.next()) |param| {
                if (eq(param, "dialect=compact")) dialect = .compact;
                if (eq(param, "gbnf=1")) gbnf = true;
            }
            const spec = lang.spec(if (gbnf) .pipe else dialect, null, gbnf) orelse
                return error.MissingSpec;
            return .{ .mime = Response.text_type, .body = spec };
        }
    }
    const endpoint: handlers.Endpoint = if (method == .POST and eq(target, "/v1/eval"))
        .eval
    else if (method == .POST and eq(target, "/v1/process"))
        .process
    else
        return try Response.json(scratch, .not_found, .{
            .@"error" = try std.fmt.allocPrint(scratch, "unknown route {s} {s}", .{
                @tagName(method), target,
            }),
        });

    const body = try scratch.alloc(u8, @intCast(len));
    if (body.len != 0) {
        const reader = req.readerExpectContinue(&.{}) catch |err| switch (err) {
            error.HttpExpectationFailed => return .{
                .status = .expectation_failed,
                .body = "{\"error\":\"unsupported expectation\"}",
            },
            error.WriteFailed => return null,
        };
        reader.readSliceAll(body) catch return .{
            .status = .bad_request,
            .body = "{\"error\":\"incomplete request body\"}",
        };
    }
    if (timeout) |timer| timer.cancel(io);
    return try handlers.post(scratch, gpa, io, endpoint, body);
}
