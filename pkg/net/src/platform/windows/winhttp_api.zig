//! Direct WinHTTP transport. Schannel validates the server certificate and hostname.
//! One async operation at a time. On close the worker waits for HANDLE_CLOSING
//! before releasing request data, the read buffer or the callback context.
const std = @import("std");
const base = @import("zigui_base");
const http = @import("../../http.zig");
const windows = std.os.windows;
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
extern "winhttp" fn WinHttpSendRequest(
    Handle,
    Wide,
    u32,
    ?[*]const u8,
    u32,
    u32,
    usize,
) callconv(.winapi) i32;
extern "winhttp" fn WinHttpReceiveResponse(Handle, ?*anyopaque) callconv(.winapi) i32;
extern "winhttp" fn WinHttpQueryHeaders(Handle, u32, ?Wide, *anyopaque, *u32, ?*u32) callconv(.winapi) i32;
extern "winhttp" fn WinHttpQueryDataAvailable(Handle, ?*u32) callconv(.winapi) i32;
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
const query_content_length = 5;
const header_not_found = 12150;
const disabled_features: u32 = 1 | 2 | 4 | 8; // Cookies, redirects, automatic authentication, keep-alive.

const status_handle_closing = 0x00000800;
const status_headers_available = 0x00020000;
const status_data_available = 0x00040000;
const status_read_complete = 0x00080000;
const status_request_error = 0x00200000;
const status_send_complete = 0x00400000;
const notifications = status_handle_closing | status_headers_available | status_data_available |
    status_read_complete | status_request_error | status_send_complete;
const wait_signaled = 0;
const wait_timeout = 258;
const infinite = std.math.maxInt(u32);
const header_prefix = "Accept-Encoding: identity\r\n";

const Error = http.Error;

/// Called only after http.streamDirect validates the method, origin and headers.
/// The POST buffer is borrowed until the final close callback, including cancellation.
pub fn transfer(
    io: Io,
    req: http.Request,
    sink: http.ChunkSink,
    host: []const u8,
    port: u16,
    secure: bool,
    target: []const u8,
    deadline: base.CancelToken,
) Error!std.http.Status {
    const cancel = req.cancel;
    const body = req.body orelse "";
    const body_len = std.math.cast(u32, body.len) orelse return error.WriteFailed;
    var host_buf: [Io.net.HostName.max_len + 1]u16 = undefined;
    var path_buf: [8194]u16 = undefined;
    if (host.len >= host_buf.len or target.len > path_buf.len - 2) return error.InvalidUrl;
    const host_w = widenAscii(&host_buf, host);
    const prefix_len: usize = if (target.len == 0 or target[0] == '?') 1 else 0;
    if (prefix_len != 0) path_buf[0] = '/';
    const target_len = prefix_len + widenAscii(path_buf[prefix_len..], target).len;
    const path_w = path_buf[0..target_len :0];

    // Allow the SDK's 16 KiB token plus protocol and content headers.
    var headers: [17 * 1024]u16 = undefined;
    defer std.crypto.secureZero(u16, &headers);
    var n = widenAscii(&headers, header_prefix).len;
    for (req.headers) |header| {
        for ([_][]const u8{ header.name, ": ", header.value, "\r\n" }) |part| {
            if (part.len >= headers.len - n) return error.InvalidHeader;
            n += widenAscii(headers[n..], part).len;
        }
    }

    try cancel.check(io);
    try deadline.check(io);
    const wide = std.unicode.utf8ToUtf16LeStringLiteral;
    const session = WinHttpOpen(wide("ZigUI"), access_no_proxy, null, null, flag_async) orelse
        return lastError();
    defer _ = WinHttpCloseHandle(session);
    const connection = WinHttpConnect(session, host_w.ptr, port, 0) orelse return lastError();
    defer _ = WinHttpCloseHandle(connection);

    var completion: Completion = .{
        .ready = CreateEventW(null, 0, 0, null) orelse return lastError(),
        .closed = undefined,
    };
    defer _ = CloseHandle(completion.ready);
    completion.closed = CreateEventW(null, 0, 0, null) orelse return lastError();
    defer _ = CloseHandle(completion.closed);

    var bytes: [8192]u8 = undefined;
    const flags = flag_escape_disable | flag_escape_disable_query |
        (if (secure) @as(u32, flag_secure) else 0);
    const method: Wide = if (req.method == .POST) wide("POST") else wide("GET");
    const request = WinHttpOpenRequest(connection, method, path_w.ptr, null, null, null, flags) orelse
        return lastError();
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

    try cancel.check(io);
    try deadline.check(io);
    if (WinHttpSendRequest(
        request,
        headers[0..n :0].ptr,
        @intCast(n),
        if (body_len == 0) null else body.ptr,
        body_len,
        body_len,
        context,
    ) == 0) return lastError();
    _ = try completion.wait(io, cancel, &deadline, status_send_complete);
    if (WinHttpReceiveResponse(request, null) == 0) return lastError();
    _ = try completion.wait(io, cancel, &deadline, status_headers_available);
    var code: u32 = undefined;
    var size: u32 = @sizeOf(u32);
    if (WinHttpQueryHeaders(request, query_numeric_status, null, &code, &size, null) == 0) return lastError();
    if (code < 200 or code > 599) return error.HttpHeadersInvalid;
    const status: std.http.Status = @fromBackingInt(@intCast(code));
    if (status.class() != .success or status == .no_content) return status;
    var remaining = try contentLength(request);
    while (true) {
        try cancel.check(io);
        try deadline.check(io);
        const len = completion.read(request, io, cancel, &deadline, &bytes) catch |err| {
            if (err == error.ReadFailed and (remaining orelse 0) != 0)
                return error.HttpBodyTruncated;
            return err;
        };
        if (len > bytes.len) return error.ReadFailed;
        if (remaining) |*left| {
            if (len > left.* or (len == 0 and left.* != 0)) return error.HttpBodyTruncated;
            left.* -= len;
        }
        if (len == 0) return status;
        if (sink.on_chunk(sink.ptr, bytes[0..len]) == .stop) return error.StreamStopped;
    }
}

// A short Content-Length body can end with a successful zero-byte native read.
// Never treat an early SSE terminator as proof that the HTTP transfer completed.
fn contentLength(request: Handle) Error!?u64 {
    var raw: [32]u16 = undefined;
    var size: u32 = @sizeOf(@TypeOf(raw));
    if (WinHttpQueryHeaders(request, query_content_length, null, &raw, &size, null) == 0) {
        if (@backingInt(windows.GetLastError()) == header_not_found) return null;
        return error.HttpHeadersInvalid;
    }
    if (size == 0 or size % 2 != 0 or size > @sizeOf(@TypeOf(raw)))
        return error.HttpHeadersInvalid;
    var length: u64 = 0;
    for (raw[0 .. size / 2]) |digit| {
        if (digit < '0' or digit > '9') return error.HttpHeadersInvalid;
        const next = std.math.mul(u64, length, 10) catch return error.HttpHeadersInvalid;
        length = std.math.add(u64, next, digit - '0') catch return error.HttpHeadersInvalid;
    }
    return length;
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
            status_request_error => if (info != null and len >= @sizeOf(AsyncResult))
                @as(*const AsyncResult, @ptrCast(@alignCast(info.?))).code
            else
                0,
            // The pointer is owned by WinHTTP and expires on callback return.
            status_data_available => if (info != null and len == @sizeOf(u32))
                @as(*align(1) const u32, @ptrCast(info.?)).*
            else
                return,
            status_read_complete => len,
            status_send_complete, status_headers_available => 0,
            else => return,
        };
        self.result.store((@as(u64, status) << 32) | value, .release);
        _ = SetEvent(self.ready);
    }

    fn read(
        self: *Completion,
        request: Handle,
        io: Io,
        cancel: *const base.CancelToken,
        deadline: *const base.CancelToken,
        bytes: []u8,
    ) Error!u32 {
        // An oversized ReadData may wait for the next SSE event. Ask for only the
        // bytes already available. A final read (not an availability hint) proves EOF.
        if (WinHttpQueryDataAvailable(request, null) == 0) return lastError();
        const ready = try self.wait(io, cancel, deadline, status_data_available);
        const take: u32 = @intCast(@min(bytes.len, @max(ready, 1)));
        if (WinHttpReadData(request, bytes.ptr, take, null) == 0) return lastError();
        return self.wait(io, cancel, deadline, status_read_complete);
    }

    fn wait(
        self: *Completion,
        io: Io,
        cancel: *const base.CancelToken,
        deadline: *const base.CancelToken,
        expected: u32,
    ) Error!u32 {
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
                    if (status != expected) return error.ReadFailed;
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
        12037, 12038, 12044, 12045, 12057, 12157, 12169, 12170, 12175, 12179 => error.TlsInitializationFailed,
        else => error.ReadFailed,
    };
}
