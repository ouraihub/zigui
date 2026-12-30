//! Synchronous transport contract. No redirects, retries or non-success body delivery.
const std = @import("std");
const api = @import("types.zig");
const http = @import("zigui_net").http;

/// Borrowed for the duration of one POST. timeout_ms is the remaining total budget.
pub const Post = struct {
    url: []const u8,
    body: []const u8,
    key: ?[]const u8,
    protocol: api.Protocol,
    streaming: bool,
    cancel: *const api.CancelToken,
    timeout_ms: u32,
};

/// Feed only successful bodies, serially. Stop immediately on false and join before returning.
pub const BodySink = struct {
    ptr: *anyopaque,
    on_chunk: *const fn (*anyopaque, []const u8) bool,

    fn accept(ptr: *anyopaque, bytes: []const u8) http.ChunkSink.Action {
        const sink: *const BodySink = @ptrCast(@alignCast(ptr));
        return if (sink.on_chunk(sink.ptr, bytes)) .more else .stop;
    }
};

pub const Transport = *const fn (std.mem.Allocator, std.Io, Post, BodySink) api.Error!u16;

pub fn send(a: std.mem.Allocator, io: std.Io, post: Post, sink: BodySink) api.Error!u16 {
    var headers = [_]http.Header{
        .{ .name = "Content-Type", .value = "application/json" },
        .{
            .name = "Accept",
            .value = if (post.streaming) "text/event-stream" else "application/json",
        },
        .{ .name = "anthropic-version", .value = "2023-06-01" },
        .{ .name = "x-api-key", .value = post.key orelse "" },
    };
    const messages = post.protocol == .anthropic_messages;
    var n: usize = if (messages) 3 else 2;
    var bearer: ?[]u8 = null;
    defer if (bearer) |value| {
        std.crypto.secureZero(u8, value);
        a.free(value);
    };
    if (post.key) |key| {
        if (!messages) {
            bearer = try std.mem.concat(a, u8, &.{ "Bearer ", key });
            headers[n] = .{ .name = "Authorization", .value = bearer.? };
        }
        n += 1;
    }
    var receiver = sink;
    const status = http.streamDirect(a, io, .{
        .method = .POST,
        .url = post.url,
        .headers = headers[0..n],
        .body = post.body,
        .cancel = post.cancel,
        .timeout_ms = post.timeout_ms,
    }, .{ .ptr = &receiver, .on_chunk = BodySink.accept }) catch |err| switch (err) {
        error.StreamStopped => return error.Canceled,
        error.Timeout, error.Canceled, error.OutOfMemory => |e| return e,
        error.HttpBodyTruncated => return error.IncompleteResponse,
        else => return error.TransportFailed,
    };
    return @intCast(@backingInt(status));
}
