//! Cancellable provider GET via WinHTTP. Schannel validates the server certificate and hostname.
const std = @import("std");
const base = @import("zigui_base");
const http = @import("zigui_net").http;
const vault = @import("../storage/vault.zig");
const windows = std.os.windows;
const validation = @import("../inventory/validation.zig");
const Io = std.Io;

const Handle = *anyopaque;
const Wide = [*:0]const u16;
const Callback = *const fn (Handle, usize, u32, ?*const anyopaque, u32) callconv(.winapi) void;
const AsyncResult = extern struct { operation: usize, code: u32 };

extern "winhttp" fn WinHttpOpen(Wide, u32, ?Wide, ?Wide, u32) callconv(.winapi) ?Handle;
extern "winhttp" fn WinHttpConnect(Handle, Wide, u16, u32) callconv(.winapi) ?Handle;
extern "winhttp" fn WinHttpOpenRequest(Handle, Wide, Wide, ?Wide, ?Wide, ?[*]const ?Wide, u32) callconv(.winapi) ?Handle;
extern "winhttp" fn WinHttpSetOption(Handle, u32, *const anyopaque, u32) callconv(.winapi) i32;
extern "winhttp" fn WinHttpSetStatusCallback(Handle, Callback, u32, usize) callconv(.winapi) usize;
extern "winhttp" fn WinHttpSendRequest(Handle, Wide, u32, ?*anyopaque, u32, u32, usize) callconv(.winapi) i32;
extern "winhttp" fn WinHttpReceiveResponse(Handle, ?*anyopaque) callconv(.winapi) i32;
extern "winhttp" fn WinHttpQueryHeaders(Handle, u32, ?Wide, *anyopaque, *u32, ?*u32) callconv(.winapi) i32;
extern "winhttp" fn WinHttpReadData(Handle, [*]u8, u32, ?*u32) callconv(.winapi) i32;
extern "winhttp" fn WinHttpCloseHandle(Handle) callconv(.winapi) i32;
extern "kernel32" fn CreateEventW(?*const anyopaque, i32, i32, ?Wide) callconv(.winapi) ?Handle;
extern "kernel32" fn SetEvent(Handle) callconv(.winapi) i32;
extern "kernel32" fn WaitForSingleObject(Handle, u32) callconv(.winapi) u32;
extern "kernel32" fn CloseHandle(Handle) callconv(.winapi) i32;

const access_no_proxy = 1;
const flag_async = 0x10000000;
const flag_secure = 0x00800000;
const flag_escape_disable = 0x40;
const flag_escape_disable_query = 0x80;
const option_context_value = 45;
const option_disable_feature = 63;
const query_numeric_status = 0x20000000 | 19;
const disabled_features: u32 = 1 | 2 | 4 | 8; // Cookies, redirects, automatic authentication, keep-alive.

const status_handle_closing = 0x00000800;
const status_headers_available = 0x00020000;
const status_read_complete = 0x00080000;
const status_request_error = 0x00200000;
const status_send_complete = 0x00400000;
const notifications = status_handle_closing | status_headers_available | status_read_complete | status_request_error | status_send_complete;
const wait_signaled = 0;
const wait_timeout = 258;
const infinite = std.math.maxInt(u32);
const header_prefix = "Accept-Encoding: identity\r\n";

const Error = base.CancelToken.Error || error{ OutOfMemory, ProviderTlsFailed, ProviderConnectionFailed, InvalidProviderUrl, StreamStopped };

/// Caller supplies a validated HTTPS or pinned IPv4 loopback URL. Any query is
/// a pre-escaped pagination cursor. Never resend credentials through a redirect.
pub fn get(io: Io, url: []const u8, request_headers: []const http.Header, cancel: *const base.CancelToken, timeout_ms: u32, sink: http.ChunkSink) Error!std.http.Status {
    var deadline: base.CancelToken = .{};
    deadline.setTimeout(io, timeout_ms);
    const uri = std.Uri.parse(url) catch return error.InvalidProviderUrl;
    const secure = std.ascii.eqlIgnoreCase(uri.scheme, "https");
    const host = (uri.host orelse return error.InvalidProviderUrl).percent_encoded;
    const path = uri.path.percent_encoded;
    const query_len = if (uri.query) |query| 1 + query.percent_encoded.len else 0;
    const target = url[url.len - path.len - query_len ..];
    var host_buf: [Io.net.HostName.max_len + 1]u16 = undefined;
    var path_buf: [validation.paged_probe_buffer_size + 2]u16 = undefined;
    const host_w = widenAscii(&host_buf, host);
    const prefix_len: usize = if (path.len == 0) 1 else 0;
    if (prefix_len != 0) path_buf[0] = '/';
    const target_len = prefix_len + widenAscii(path_buf[prefix_len..], target).len;
    const path_w = path_buf[0..target_len :0];

    // Room for the single credential and the fixed protocol/accept headers.
    var headers: [vault.max_key_bytes + 256]u16 = undefined;
    defer std.crypto.secureZero(u16, &headers);
    var n = widenAscii(&headers, header_prefix).len;
    for (request_headers) |header| {
        for ([_][]const u8{ header.name, ": ", header.value, "\r\n" }) |part| {
            if (part.len >= headers.len - n) return error.ProviderConnectionFailed;
            n += widenAscii(headers[n..], part).len;
        }
    }

    try cancel.check(io);
    const session = WinHttpOpen(std.unicode.utf8ToUtf16LeStringLiteral("Autocode"), access_no_proxy, null, null, flag_async) orelse return lastError();
    defer _ = WinHttpCloseHandle(session);
    const connection = WinHttpConnect(session, host_w.ptr, uri.port orelse if (secure) 443 else 80, 0) orelse return lastError();
    defer _ = WinHttpCloseHandle(connection);

    var completion: Completion = .{
        .ready = CreateEventW(null, 0, 0, null) orelse return lastError(),
        .closed = undefined,
    };
    defer _ = CloseHandle(completion.ready);
    completion.closed = CreateEventW(null, 0, 0, null) orelse return lastError();
    defer _ = CloseHandle(completion.closed);

    var bytes: [8192]u8 = undefined;
    const flags: u32 = flag_escape_disable | flag_escape_disable_query | (if (secure) @as(u32, flag_secure) else 0);
    const request = WinHttpOpenRequest(connection, std.unicode.utf8ToUtf16LeStringLiteral("GET"), path_w.ptr, null, null, null, flags) orelse return lastError();
    var callback_installed = false;
    defer {
        // WinHTTP may still access the pending read buffer and callback context after close.
        if (WinHttpCloseHandle(request) == 0) unreachable;
        if (callback_installed and WaitForSingleObject(completion.closed, infinite) != wait_signaled) unreachable;
    }
    if (WinHttpSetOption(request, option_disable_feature, &disabled_features, @sizeOf(u32)) == 0) return lastError();
    const context = @intFromPtr(&completion);
    if (WinHttpSetOption(request, option_context_value, &context, @sizeOf(usize)) == 0) return lastError();
    if (WinHttpSetStatusCallback(request, Completion.callback, notifications, 0) == std.math.maxInt(usize)) return lastError();
    callback_installed = true;

    if (WinHttpSendRequest(request, headers[0..n :0].ptr, @intCast(n), null, 0, 0, context) == 0) return lastError();
    _ = try completion.wait(io, cancel, &deadline, status_send_complete);
    if (WinHttpReceiveResponse(request, null) == 0) return lastError();
    _ = try completion.wait(io, cancel, &deadline, status_headers_available);
    var code: u32 = undefined;
    var size: u32 = @sizeOf(u32);
    if (WinHttpQueryHeaders(request, query_numeric_status, null, &code, &size, null) == 0) return lastError();
    if (code < 200 or code > 599) return error.ProviderConnectionFailed;
    const status: std.http.Status = @fromBackingInt(@intCast(code));
    if (status.class() != .success) return status;
    while (true) {
        if (WinHttpReadData(request, &bytes, bytes.len, null) == 0) return lastError();
        const len = try completion.wait(io, cancel, &deadline, status_read_complete);
        if (len == 0) return status;
        if (len > bytes.len) return error.ProviderConnectionFailed;
        if (sink.on_chunk(sink.ptr, bytes[0..len]) == .stop) return error.StreamStopped;
    }
}

fn widenAscii(buffer: []u16, input: []const u8) [:0]u16 {
    for (input, buffer[0..input.len]) |ch, *out| out.* = ch;
    buffer[input.len] = 0;
    return buffer[0..input.len :0];
}

const Completion = struct {
    ready: Handle,
    closed: Handle,
    result: std.atomic.Value(u64) = .init(0),

    fn callback(_: Handle, context: usize, status: u32, info: ?*const anyopaque, len: u32) callconv(.winapi) void {
        if (context == 0) return;
        const self: *Completion = @ptrFromInt(context);
        if (status == status_handle_closing) {
            _ = SetEvent(self.closed);
            return;
        }
        const value: u32 = switch (status) {
            status_request_error => if (info != null and len >= @sizeOf(AsyncResult)) @as(*const AsyncResult, @ptrCast(@alignCast(info.?))).code else 0,
            status_read_complete => len,
            status_send_complete, status_headers_available => 0,
            else => return,
        };
        self.result.store((@as(u64, status) << 32) | value, .release);
        _ = SetEvent(self.ready);
    }

    fn wait(self: *Completion, io: Io, cancel: *const base.CancelToken, deadline: *const base.CancelToken, expected: u32) Error!u32 {
        while (true) {
            try cancel.check(io);
            try deadline.check(io);
            switch (WaitForSingleObject(self.ready, 5)) {
                wait_timeout => continue,
                wait_signaled => {
                    try cancel.check(io);
                    try deadline.check(io);
                    const result = self.result.load(.acquire);
                    const status = result >> 32;
                    const value: u32 = @truncate(result);
                    if (status == status_request_error) return mapError(value);
                    if (status != expected) return error.ProviderConnectionFailed;
                    return value;
                },
                else => return lastError(),
            }
        }
    }
};

fn lastError() Error {
    return mapError(@backingInt(windows.GetLastError()));
}

fn mapError(code: u32) Error {
    return switch (code) {
        8, 14 => error.OutOfMemory,
        12002 => error.Timeout,
        12017 => error.Canceled,
        // Date/name/CA/revocation/Schannel/security-policy failures, or client cert required.
        12037, 12038, 12044, 12045, 12057, 12157, 12169, 12170, 12175, 12179 => error.ProviderTlsFailed,
        else => error.ProviderConnectionFailed,
    };
}
