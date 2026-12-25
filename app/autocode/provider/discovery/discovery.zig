//! Protocol-aware model listings. The host owns scheduling and applying results.
const std = @import("std");
const builtin = @import("builtin");
const base = @import("zigui_base");
const http = @import("zigui_net").http;
const Protocol = @import("../inventory/protocol.zig").Protocol;
const validation = @import("../inventory/validation.zig");
const vault = @import("../storage/vault.zig");
const Allocator = std.mem.Allocator;

// Bound the entire listing, not just each HTTP request.
const max_response_bytes = 1024 * 1024;
const max_pages = 64;
const timeout_ms = 20_000;
const bearer = "Bearer ";

const Row = struct { id: []const u8 };
const OpenAiPage = struct { data: []const Row };
const AnthropicPage = struct { data: []const Row, has_more: bool = false, last_id: ?[]const u8 = null };

/// `key` is borrowed plaintext; pass an empty slice for an unauthenticated endpoint.
/// Invoke on a worker with a thread-safe allocator. Owns each returned model and the slice.
pub fn discover(a: Allocator, io: std.Io, url: []const u8, protocol: Protocol, key: []const u8, cancel: *const base.CancelToken) ![]const []const u8 {
    var url_buffer: [validation.probe_buffer_size]u8 = undefined;
    const target = try validation.probeUrl(&url_buffer, url);
    if (key.len != 0) try vault.validatePlaintext(key);

    var headers: [3]http.Header = undefined;
    var authorization: [bearer.len + vault.max_key_bytes]u8 = undefined;
    defer if (key.len != 0 and protocol != .anthropic_messages) vault.zero(authorization[0 .. bearer.len + key.len]);
    headers[0] = .{ .name = "Accept", .value = "application/json" };
    var header_count: usize = 1;
    if (protocol == .anthropic_messages) {
        headers[header_count] = .{ .name = "anthropic-version", .value = "2023-06-01" };
        header_count += 1;
        if (key.len != 0) {
            headers[header_count] = .{ .name = "x-api-key", .value = key };
            header_count += 1;
        }
    } else if (key.len != 0) {
        @memcpy(authorization[0..bearer.len], bearer);
        @memcpy(authorization[bearer.len..][0..key.len], key);
        headers[header_count] = .{ .name = "Authorization", .value = authorization[0 .. bearer.len + key.len] };
        header_count += 1;
    }

    var collector: Collector = .{ .allocator = a };
    defer collector.bytes.deinit(a);
    var models: Models = .{};
    defer models.deinit(a);
    var cursors: [max_pages - 1][]const u8 = undefined;
    var cursor_count: usize = 0;
    defer for (cursors[0..cursor_count]) |cursor| a.free(cursor);
    var page_buffer: [validation.paged_probe_buffer_size]u8 = undefined;
    var page_url = target;
    const deadline = std.Io.Timestamp.now(io, .awake).nanoseconds + timeout_ms * std.time.ns_per_ms;
    while (true) {
        try cancel.check(io);
        const remaining = deadline - std.Io.Timestamp.now(io, .awake).nanoseconds;
        if (remaining <= 0) return error.Timeout;
        const remaining_ms: u32 = @intCast(@divTrunc(remaining + std.time.ns_per_ms - 1, std.time.ns_per_ms));
        collector.bytes.clearRetainingCapacity();
        try fetchPage(a, io, page_url, headers[0..header_count], cancel, remaining_ms, &collector);

        if (protocol != .anthropic_messages) {
            const parsed = try parsePage(OpenAiPage, a, collector.bytes.items);
            defer parsed.deinit();
            try models.add(a, parsed.value.data);
            break;
        }

        const parsed = try parsePage(AnthropicPage, a, collector.bytes.items);
        defer parsed.deinit();
        try models.add(a, parsed.value.data);
        if (!parsed.value.has_more) break;
        if (parsed.value.data.len == 0) return error.InvalidProviderResponse;
        const cursor = parsed.value.last_id orelse return error.InvalidProviderResponse;
        if (cursor_count == cursors.len) return error.ProviderResponseTooLarge;
        for (cursors[0..cursor_count]) |prior| {
            if (std.mem.eql(u8, prior, cursor)) return error.InvalidProviderResponse;
        }
        page_url = try validation.pagedProbeUrl(&page_buffer, target, cursor);
        cursors[cursor_count] = try a.dupe(u8, cursor);
        cursor_count += 1;
    }
    try cancel.check(io);
    if (std.Io.Timestamp.now(io, .awake).nanoseconds >= deadline) return error.Timeout;
    return models.ids.toOwnedSlice(a);
}

fn fetchPage(a: Allocator, io: std.Io, url: []const u8, headers: []const http.Header, cancel: *const base.CancelToken, budget_ms: u32, collector: *Collector) !void {
    const sink: http.ChunkSink = .{ .ptr = collector, .on_chunk = Collector.chunk };
    const status = request(a, io, url, headers, cancel, budget_ms, sink) catch |err| switch (err) {
        error.StreamStopped => return collector.err orelse error.ProviderConnectionFailed,
        error.Canceled, error.Timeout, error.OutOfMemory, error.ProviderTlsFailed => |e| return e,
        else => return error.ProviderConnectionFailed,
    };
    switch (status.class()) {
        .success => {},
        .redirect => return error.ProviderRedirectRejected,
        else => return if (status == .unauthorized or status == .forbidden) error.ProviderUnauthorized else error.ProviderHttpError,
    }
}

fn request(a: Allocator, io: std.Io, url: []const u8, headers: []const http.Header, cancel: *const base.CancelToken, budget_ms: u32, sink: http.ChunkSink) !std.http.Status {
    if (comptime builtin.os.tag == .windows) return @import("windows_http.zig").get(io, url, headers, cancel, budget_ms, sink);

    return http.stream(a, io, .{
        .url = url,
        .headers = headers,
        .timeout_ms = budget_ms,
        .cancel = cancel,
        .follow_redirects = false,
    }, sink) catch |err| switch (err) {
        error.TlsInitializationFailed, error.CertificateBundleLoadFailure => error.ProviderTlsFailed,
        else => |e| e,
    };
}

const Collector = struct {
    allocator: Allocator,
    bytes: std.ArrayList(u8) = .empty,
    received: usize = 0,
    err: ?error{ ProviderResponseTooLarge, OutOfMemory } = null,

    fn chunk(ctx: *anyopaque, data: []const u8) http.ChunkSink.Action {
        const self: *Collector = @ptrCast(@alignCast(ctx));
        if (data.len > max_response_bytes - self.received) {
            self.err = error.ProviderResponseTooLarge;
            return .stop;
        }
        self.bytes.appendSlice(self.allocator, data) catch {
            self.err = error.OutOfMemory;
            return .stop;
        };
        self.received += data.len;
        return .more;
    }
};

fn parsePage(comptime Page: type, a: Allocator, bytes: []const u8) !std.json.Parsed(Page) {
    return std.json.parseFromSlice(Page, a, bytes, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidProviderResponse,
    };
}

const Models = struct {
    seen: std.StringHashMapUnmanaged(void) = .empty,
    ids: std.ArrayList([]const u8) = .empty,

    fn deinit(self: *Models, a: Allocator) void {
        self.seen.deinit(a);
        for (self.ids.items) |id| a.free(id);
        self.ids.deinit(a);
    }

    fn add(self: *Models, a: Allocator, rows: []const Row) !void {
        if (rows.len > validation.max_models) return error.ProviderModelLimit;
        for (rows) |row| {
            try validation.model(row.id);
            const entry = try self.seen.getOrPut(a, row.id);
            if (entry.found_existing) continue;
            errdefer _ = self.seen.remove(row.id);
            if (self.ids.items.len == validation.max_models) return error.ProviderModelLimit;
            const id = try a.dupe(u8, row.id);
            errdefer a.free(id);
            try self.ids.append(a, id);
            entry.key_ptr.* = id;
        }
    }
};

pub fn freeModels(a: Allocator, models: []const []const u8) void {
    for (models) |id| a.free(id);
    a.free(models);
}
