//! Local TCP transport for DAP and Inspector endpoint identity checks.
//! Verify the established server endpoint belongs to the approved child before sending DAP.
const std = @import("std");
const Io = std.Io;
const ws = std.os.windows.ws2_32;
const Socket = usize;
const invalid = std.math.maxInt(Socket);
const loopback = @as(u32, @bitCast([4]u8{ 127, 0, 0, 1 }));
const data_ready: i16 = 0x0300;
const write_ready: i16 = 0x0010;
const Poll = extern struct { fd: Socket, events: i16, revents: i16 = 0 };
const Row = extern struct { state: u32, local: u32, local_port: u32, remote: u32, remote_port: u32, pid: u32 };

extern "ws2_32" fn WSAStartup(u16, *anyopaque) callconv(.winapi) i32;
extern "ws2_32" fn WSACleanup() callconv(.winapi) i32;
extern "ws2_32" fn WSAGetLastError() callconv(.winapi) i32;
extern "ws2_32" fn WSASocketW(i32, i32, i32, ?*anyopaque, u32, u32) callconv(.winapi) Socket;
extern "ws2_32" fn closesocket(Socket) callconv(.winapi) i32;
extern "ws2_32" fn bind(Socket, *const ws.sockaddr.in, i32) callconv(.winapi) i32;
extern "ws2_32" fn connect(Socket, *const ws.sockaddr.in, i32) callconv(.winapi) i32;
extern "ws2_32" fn getsockname(Socket, *ws.sockaddr.in, *i32) callconv(.winapi) i32;
extern "ws2_32" fn getsockopt(Socket, i32, i32, *i32, *i32) callconv(.winapi) i32;
extern "ws2_32" fn setsockopt(Socket, i32, i32, *const u32, i32) callconv(.winapi) i32;
extern "ws2_32" fn ioctlsocket(Socket, u32, *u32) callconv(.winapi) i32;
extern "ws2_32" fn WSAPoll(*Poll, u32, i32) callconv(.winapi) i32;
extern "ws2_32" fn recv(Socket, [*]u8, i32, i32) callconv(.winapi) i32;
extern "ws2_32" fn send(Socket, [*]const u8, i32, i32) callconv(.winapi) i32;
extern "iphlpapi" fn GetExtendedTcpTable(?*anyopaque, *u32, i32, u32, i32, u32) callconv(.winapi) u32;
extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;

pub const Runtime = struct {
    pub fn init() !Runtime {
        var storage: [512]u8 align(8) = undefined;
        if (WSAStartup(0x0202, &storage) != 0) return error.TcpUnavailable;
        return .{};
    }

    pub fn deinit(_: Runtime) void {
        _ = WSACleanup();
    }
};

fn socket() !Socket {
    const s = WSASocketW(ws.AF.INET, ws.SOCK.STREAM, 6, null, 0, 0x80); // WSA_FLAG_NO_HANDLE_INHERIT
    if (s == invalid) return error.TcpUnavailable;
    return s;
}

fn local(s: Socket) !ws.sockaddr.in {
    var addr: ws.sockaddr.in = undefined;
    var size: i32 = @sizeOf(ws.sockaddr.in);
    if (getsockname(s, &addr, &size) != 0 or addr.addr != loopback) return error.TcpUnavailable;
    return addr;
}

pub fn address(buffer: []u8, port: u16) ![]const u8 {
    return std.fmt.bufPrint(buffer, "listen://127.0.0.1:{d}", .{port});
}

pub fn choosePort() !u16 {
    const s = try socket();
    defer _ = closesocket(s);
    const addr: ws.sockaddr.in = .{ .port = 0, .addr = loopback };
    if (bind(s, &addr, @sizeOf(ws.sockaddr.in)) != 0) return error.TcpUnavailable;
    return std.mem.bigToNative(u16, (try local(s)).port);
}

const Peer = enum { ready, absent, different };

const TcpTable = struct {
    bytes: []align(@alignOf(Row)) u8,
    rows: []const Row,

    fn read(gpa: std.mem.Allocator, kind: i32) !?TcpTable {
        var size: u32 = 0;
        if (GetExtendedTcpTable(null, &size, 0, ws.AF.INET, kind, 0) != 122 or size > 4 * 1024 * 1024) return error.TcpUnavailable;
        const buf = try gpa.alignedAlloc(u8, .of(Row), size);
        errdefer gpa.free(buf);
        switch (GetExtendedTcpTable(buf.ptr, &size, 0, ws.AF.INET, kind, 0)) {
            0 => {},
            122 => {
                gpa.free(buf);
                return null;
            },
            else => return error.TcpUnavailable,
        }
        if (size < 4 or size > buf.len) return error.TcpUnavailable;
        const count = std.mem.readInt(u32, buf[0..4], .little);
        if (count > (size - 4) / @sizeOf(Row)) return error.TcpUnavailable;
        const rows: [*]const Row = @ptrCast(@alignCast(buf[4..].ptr));
        return .{ .bytes = buf, .rows = rows[0..count] };
    }
};

fn owner(gpa: std.mem.Allocator, kind: i32, own_port: u16, server_port: u16, pid: u32) !Peer {
    const table = try TcpTable.read(gpa, kind) orelse return .absent;
    defer gpa.free(table.bytes);
    for (table.rows) |row| {
        if (row.local != loopback or @as(u16, @truncate(row.local_port)) != server_port) continue;
        if (if (kind == 3) row.state == 2 else row.state == 5 and row.remote == loopback and
            @as(u16, @truncate(row.remote_port)) == own_port)
            return if (row.pid == pid) .ready else .different;
    }
    return .absent;
}

/// Check the Inspector port against the selected PID without speaking to the endpoint.
pub fn checkListener(gpa: std.mem.Allocator, port: u16, pid: u32) !void {
    if (try owner(gpa, 3, 0, std.mem.nativeToBig(u16, port), pid) != .ready)
        return error.AttachFailed;
}

/// Observe IPv4 listeners without sending requests to somebody else's service.
pub fn serviceListening(gpa: std.mem.Allocator, port: u16, child: ?*const @import("zigui_proc").Child) !bool {
    const table = try TcpTable.read(gpa, 3) orelse return false;
    defer gpa.free(table.bytes);
    const network_port = std.mem.nativeToBig(u16, port);
    var listening = false;
    for (table.rows) |row| {
        if (row.state != 2 or (row.local != loopback and row.local != 0) or
            @as(u16, @truncate(row.local_port)) != network_port) continue;
        const server = child orelse return error.ServerPortInUse;
        if (!server.ownsProcess(row.pid)) return error.ServerPortInUse;
        listening = true;
    }
    return listening;
}

/// All calls run on the session worker. The caller's child handle pins the PID.
pub fn open(gpa: std.mem.Allocator, io: Io, port: u16, pid: u32, timeout_ms: u32, canceled: *const fn (*anyopaque) bool, ctx: *anyopaque) !Socket {
    if (pid == 0 or port == 0) return error.TcpUnavailable;
    const deadline = GetTickCount64() + timeout_ms;
    while (!canceled(ctx)) {
        if (try attempt(gpa, io, port, pid, deadline, canceled, ctx)) |s| return s;
        const remaining = deadline -| GetTickCount64();
        if (remaining == 0) return error.TcpTimeout;
        try io.sleep(.fromMilliseconds(@min(remaining, 20)), .awake);
    }
    return error.Canceled;
}

fn attempt(gpa: std.mem.Allocator, io: Io, port: u16, pid: u32, deadline: u64, canceled: *const fn (*anyopaque) bool, ctx: *anyopaque) !?Socket {
    const s = try socket();
    var keep = false;
    defer if (!keep) {
        _ = closesocket(s);
    };
    const addr: ws.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, port), .addr = loopback };
    var nonblocking: u32 = 1;
    if (ioctlsocket(s, 0x8004667e, &nonblocking) != 0) return error.TcpUnavailable; // FIONBIO
    if (connect(s, &addr, @sizeOf(ws.sockaddr.in)) != 0) {
        if (WSAGetLastError() != 10035) return null;
        while (true) {
            if (canceled(ctx)) return error.Canceled;
            const delay = @min(20, deadline -| GetTickCount64());
            var item: Poll = .{ .fd = s, .events = write_ready };
            const count = WSAPoll(&item, 1, @intCast(delay));
            if (count < 0) return error.TcpUnavailable;
            if (count > 0) break;
            if (delay == 0) return null;
        }
        var err: i32 = undefined;
        var len: i32 = @sizeOf(i32);
        if (getsockopt(s, ws.SOL.SOCKET, ws.SO.ERROR, &err, &len) != 0 or err != 0) return null;
    }
    const own_port = (try local(s)).port;
    while (!canceled(ctx)) {
        switch (try owner(gpa, 4, own_port, addr.port, pid)) {
            .different => return error.TcpWrongProcess,
            .ready => {
                nonblocking = 0;
                if (ioctlsocket(s, 0x8004667e, &nonblocking) != 0) return error.TcpUnavailable;
                const limit: u32 = 600;
                if (setsockopt(s, ws.SOL.SOCKET, ws.SO.RCVTIMEO, &limit, 4) != 0 or setsockopt(s, ws.SOL.SOCKET, ws.SO.SNDTIMEO, &limit, 4) != 0)
                    return error.TcpUnavailable;
                keep = true;
                return s;
            },
            .absent => {},
        }
        const remaining = deadline -| GetTickCount64();
        if (remaining == 0) return null;
        try io.sleep(.fromMilliseconds(@min(remaining, 10)), .awake);
    }
    return error.Canceled;
}

pub const Connection = struct {
    socket: Socket,
    reader: Io.Reader,
    writer: Io.Writer,
    canceled: *const fn (*anyopaque) bool,
    context: *anyopaque,

    /// Keep pinned after creation. The session owns both directions.
    pub fn init(s: Socket, rx: []u8, tx: []u8, canceled: *const fn (*anyopaque) bool, context: *anyopaque) Connection {
        return .{ .socket = s, .reader = .{ .vtable = &.{ .stream = stream }, .buffer = rx, .seek = 0, .end = 0 }, .writer = .{ .vtable = &.{ .drain = drain }, .buffer = tx }, .canceled = canceled, .context = context };
    }

    pub fn deinit(self: *Connection) void {
        _ = closesocket(self.socket);
    }

    pub fn ready(ctx: *anyopaque) !bool {
        const self: *Connection = @ptrCast(@alignCast(ctx));
        var item: Poll = .{ .fd = self.socket, .events = data_ready };
        const result = WSAPoll(&item, 1, 0);
        if (result < 0) return error.TcpUnavailable;
        return result != 0;
    }

    fn stream(reader: *Io.Reader, writer: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const self: *Connection = @fieldParentPtr("reader", reader);
        if (self.canceled(self.context)) return error.ReadFailed;
        if (limit == .nothing) return 0;
        const dest = limit.slice(try writer.writableSliceGreedy(1));
        const received = recv(self.socket, dest.ptr, @intCast(@min(dest.len, std.math.maxInt(i32))), 0);
        if (received == 0) return error.EndOfStream;
        if (received < 0) return error.ReadFailed;
        const n: usize = @intCast(received);
        writer.advance(n);
        return n;
    }

    fn drain(writer: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const self: *Connection = @fieldParentPtr("writer", writer);
        if (self.canceled(self.context)) return error.WriteFailed;
        if (writer.end != 0) return writer.consume(try self.sendBytes(writer.buffered()));
        for (data, 0..) |bytes, i| {
            if (bytes.len != 0 and (i + 1 != data.len or splat != 0)) return self.sendBytes(bytes);
        }
        return 0;
    }

    fn sendBytes(self: *Connection, bytes: []const u8) Io.Writer.Error!usize {
        const n = send(self.socket, bytes.ptr, @intCast(bytes.len), 0);
        return if (n <= 0) error.WriteFailed else @intCast(n);
    }
};

fn neverCancel(_: *anyopaque) bool {
    return false;
}

test "debugger TCP bounds connection retries" {
    const t = std.testing;
    const runtime = try Runtime.init();
    defer runtime.deinit();
    var marker: u8 = 0;
    const port = try choosePort();
    try t.expectError(error.TcpTimeout, open(t.allocator, t.io, port, 1, 25, neverCancel, &marker));
}
