//! Local path handoff between interactive windows using the same config directory.
const std = @import("std");
const ui = @import("zigui_ui");
const w = std.os.windows;
const Handle = w.HANDLE;
const max_path = std.Io.Dir.max_path_bytes;
const timeout_ms = 750;
const pipe_access_duplex = 3;
const pipe_type_message = 4;
const pipe_readmode_message = 2;
const pipe_reject_remote_clients = 8;

pub const Listener = struct {
    window: *ui.platform.Window = undefined,
    io: std.Io = undefined,
    stop: ?Handle = null,
    event: Handle = undefined,
    pipe: Handle = undefined,
    thread: std.Thread = undefined,
    mutex: std.Io.Mutex = .init,
    len: usize = 0,
    pending: [max_path]u8 = undefined,

    pub fn init(self: *Listener, window: *ui.platform.Window, io: std.Io, config: std.Io.Dir) !void {
        const name = try pipeName(io, config);
        const stop = try makeEvent();
        errdefer w.CloseHandle(stop);
        const event = try makeEvent();
        errdefer w.CloseHandle(event);
        // Message boundaries bound each path. Reject remote clients at the kernel boundary.
        const pipe = CreateNamedPipeW(&name, pipe_access_duplex | file_flag_overlapped, pipe_type_message | pipe_readmode_message | pipe_reject_remote_clients, 255, 1, max_path, timeout_ms, null);
        if (pipe == w.INVALID_HANDLE_VALUE) return error.RoutingUnavailable;
        errdefer w.CloseHandle(pipe);
        self.* = .{ .window = window, .io = io, .stop = stop, .event = event, .pipe = pipe };
        self.thread = std.Thread.spawn(.{}, run, .{self}) catch |err| {
            self.stop = null;
            return err;
        };
    }

    pub fn deinit(self: *Listener) void {
        const stop = self.stop orelse return;
        _ = SetEvent(stop);
        self.thread.join();
        w.CloseHandle(self.pipe);
        w.CloseHandle(self.event);
        w.CloseHandle(stop);
        self.stop = null;
    }

    /// Called only on the UI thread. The receiving window validates the path again.
    pub fn take(self: *Listener, out: *[max_path]u8) ?[]const u8 {
        if (self.stop == null) return null;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.len == 0) return null;
        const data = out[0..self.len];
        @memcpy(data, self.pending[0..self.len]);
        self.len = 0;
        return data;
    }

    fn run(self: *Listener) void {
        const op: Pipe = .{ .handle = self.pipe, .event = self.event, .stop = self.stop };
        while (WaitForSingleObject(self.stop.?, 0) != 0) {
            if (!op.connect()) return;
            self.receive(op);
            _ = DisconnectNamedPipe(self.pipe);
        }
    }

    fn receive(self: *Listener, op: Pipe) void {
        var pid: u32 = 0;
        if (GetNamedPipeClientProcessId(self.pipe, &pid) == 0 or !trusted(pid)) return;
        var bytes: [max_path]u8 = undefined;
        const n = op.read(&bytes) orelse return;
        // Check the message's token as well as the kernel-reported client PID.
        if (!trustedClient(self.pipe)) return;
        const path = bytes[0..n];
        if (!fullyQualified(path) or !std.unicode.utf8ValidateSlice(path) or
            std.mem.indexOfScalar(u8, path, 0) != null) return;
        self.mutex.lockUncancelable(self.io);
        const accepted = self.len == 0;
        if (accepted) {
            @memcpy(self.pending[0..path.len], path);
            self.len = path.len;
        }
        self.mutex.unlock(self.io);
        if (accepted) self.window.waker().wake();
        if (op.write(if (accepted) "1" else "0")) {
            // Wait for the client to consume the acknowledgement before disconnecting.
            _ = op.read(bytes[0..1]);
        }
    }
};

fn fullyQualified(path: []const u8) bool {
    return switch (std.Io.Dir.path.getWin32PathType(u8, path)) {
        .drive_absolute, .unc_absolute => true,
        else => false,
    };
}

pub fn forward(_: std.mem.Allocator, io: std.Io, config: std.Io.Dir, path: []const u8) bool {
    if (path.len > max_path or !fullyQualified(path)) return false;
    const peer = openPeer(io, config) orelse return false;
    defer w.CloseHandle(peer.handle);
    const event = makeEvent() catch return false;
    defer w.CloseHandle(event);
    const op: Pipe = .{ .handle = peer.handle, .event = event };
    _ = AllowSetForegroundWindow(peer.pid);
    if (!op.write(path)) return false;
    var ack: [1]u8 = undefined;
    return op.read(&ack) == 1 and ack[0] == '1';
}

fn trustedClient(pipe: Handle) bool {
    const ours = token(w.GetCurrentProcess()) orelse return false;
    defer w.CloseHandle(ours);
    if (ImpersonateNamedPipeClient(pipe) == 0) return false;
    var theirs: Handle = undefined;
    const opened = OpenThreadToken(w.GetCurrentThread(), 8, 1, &theirs) != 0;
    if (RevertToSelf() == 0) @panic("could not revert path-routing impersonation");
    if (!opened) return false;
    defer w.CloseHandle(theirs);
    return sameToken(ours, theirs);
}

pub fn hasPeer(io: std.Io, config: std.Io.Dir) bool {
    const peer = openPeer(io, config) orelse return false;
    w.CloseHandle(peer.handle);
    return true;
}

/// std.process.spawn quotes argv for the Windows command-line parser; no shell is involved.
pub fn spawn(gpa: std.mem.Allocator, io: std.Io, config: ?std.Io.Dir, locale: []const u8, path: []const u8) !void {
    const exe = try std.process.executablePathAlloc(io, gpa);
    defer gpa.free(exe);
    var storage: [max_path]u8 = undefined;
    const config_path = if (config) |dir| storage[0..try dir.realPath(io, &storage)] else null;
    var argv: [8][]const u8 = undefined;
    argv[0..4].* = .{ exe, "--new-window", "--locale", locale };
    var len: usize = 4;
    if (config_path) |dir| {
        argv[len..][0..2].* = .{ "--config-dir", dir };
        len += 2;
    }
    argv[len..][0..2].* = .{ "--", path };
    const child = try std.process.spawn(io, .{
        .exe = .{ .explicit = .{ .dir = .cwd(), .path = exe } },
        .argv = argv[0 .. len + 2],
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .create_no_window = true,
    });
    w.CloseHandle(child.thread_handle);
    w.CloseHandle(child.id.?);
}

const prefix = "\\\\.\\pipe\\Autocode.Open.v1.";
const Name = [prefix.len + 64:0]u16;

fn pipeName(io: std.Io, config: std.Io.Dir) !Name {
    var config_path: [max_path]u8 = undefined;
    const canonical = config_path[0..try config.realPath(io, &config_path)];
    var id: extern struct { volume: u64, file: [16]u8 } = undefined;
    if (GetFileInformationByHandleEx(config.handle, 18, &id, @sizeOf(@TypeOf(id))) == 0)
        return error.RoutingUnavailable;
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update(canonical);
    hash.update(std.mem.asBytes(&id));
    const hex = std.fmt.bytesToHex(hash.finalResult(), .lower);
    var name: Name = undefined;
    for (prefix, 0..) |byte, i| name[i] = byte;
    for (hex, prefix.len..) |byte, i| name[i] = byte;
    name[prefix.len + hex.len] = 0;
    return name;
}

fn openPeer(io: std.Io, config: std.Io.Dir) ?struct { handle: Handle, pid: u32 } {
    const name = pipeName(io, config) catch return null;
    // Identification-only QoS prevents an unknown server from impersonating the caller.
    const handle = CreateFileW(&name, 0xc0000000, 0, null, 3, file_flag_overlapped | 0x00110000, null);
    if (handle == w.INVALID_HANDLE_VALUE) return null;
    var pid: u32 = 0;
    if (GetNamedPipeServerProcessId(handle, &pid) == 0 or !trusted(pid)) {
        w.CloseHandle(handle);
        return null;
    }
    return .{ .handle = handle, .pid = pid };
}

fn trusted(pid: u32) bool {
    const current = w.GetCurrentProcess();
    const remote = OpenProcess(0x1000, 0, pid) orelse return false;
    defer w.CloseHandle(remote);
    const ours = token(current) orelse return false;
    defer w.CloseHandle(ours);
    const theirs = token(remote) orelse return false;
    defer w.CloseHandle(theirs);
    if (!sameToken(ours, theirs)) return false;
    var our_image: [w.PATH_MAX_WIDE]u16 = undefined;
    var their_image: [w.PATH_MAX_WIDE]u16 = undefined;
    var our_len: u32 = our_image.len;
    var their_len: u32 = their_image.len;
    return QueryFullProcessImageNameW(current, 0, &our_image, &our_len) != 0 and
        QueryFullProcessImageNameW(remote, 0, &their_image, &their_len) != 0 and
        std.mem.eql(u16, our_image[0..our_len], their_image[0..their_len]);
}

/// Same user, session, elevation, integrity and executable image as this process.
pub const sameProcessImage = trusted;

fn sameToken(ours: Handle, theirs: Handle) bool {
    // TokenUser and TokenIntegrityLevel contain a SID_AND_ATTRIBUTES followed by the SID.
    var a: SidBuffer = undefined;
    var b: SidBuffer = undefined;
    for ([_]u32{ 1, 25 }) |class| {
        if (!tokenInfo(ours, class, &a) or !tokenInfo(theirs, class, &b) or EqualSid(a.sid, b.sid) == 0) return false;
    }
    // Same Windows session, elevation, and AppContainer status as well.
    for ([_]u32{ 12, 20, 29 }) |class| {
        var x: u32 = undefined;
        var y: u32 = undefined;
        if (!tokenInfo(ours, class, &x) or !tokenInfo(theirs, class, &y) or x != y) return false;
    }
    return true;
}

const SidBuffer = extern struct { sid: *anyopaque, attributes: u32, storage: [68]u8 };

fn token(process: Handle) ?Handle {
    var result: Handle = undefined;
    return if (OpenProcessToken(process, 8, &result) != 0) result else null;
}

fn tokenInfo(handle: Handle, class: u32, out: anytype) bool {
    var size: u32 = undefined;
    return GetTokenInformation(handle, class, out, @sizeOf(@TypeOf(out.*)), &size) != 0;
}

const Overlapped = extern struct {
    internal: usize = 0,
    internal_high: usize = 0,
    offset: u32 = 0,
    offset_high: u32 = 0,
    event: Handle,
};
const file_flag_overlapped = 0x40000000;
const error_io_pending = 997;
const error_no_data = 232;
const error_pipe_connected = 535;

fn makeEvent() !Handle {
    return CreateEventW(null, 1, 0, null) orelse error.RoutingUnavailable;
}

const Pipe = struct {
    handle: Handle,
    event: Handle,
    stop: ?Handle = null,

    fn begin(self: Pipe) Overlapped {
        _ = ResetEvent(self.event);
        return .{ .event = self.event };
    }

    fn finish(self: Pipe, operation: *Overlapped, wait_ms: u32) ?usize {
        const signaled = if (self.stop) |stop|
            WaitForMultipleObjects(2, &.{ self.event, stop }, 0, wait_ms)
        else
            WaitForSingleObject(self.event, wait_ms);
        var count: u32 = undefined;
        if (signaled == 0) {
            return if (GetOverlappedResult(self.handle, operation, &count, 0) != 0) count else null;
        }
        _ = CancelIoEx(self.handle, operation);
        // The kernel must release the overlapped storage before we return.
        _ = GetOverlappedResult(self.handle, operation, &count, 1);
        return null;
    }

    fn connect(self: Pipe) bool {
        while (true) {
            var operation = self.begin();
            if (ConnectNamedPipe(self.handle, &operation) != 0) return true;
            switch (GetLastError()) {
                error_pipe_connected => return true,
                error_io_pending => return self.finish(&operation, std.math.maxInt(u32)) != null,
                error_no_data => _ = DisconnectNamedPipe(self.handle), // Peer closed before ConnectNamedPipe.
                else => return false,
            }
        }
    }

    fn read(self: Pipe, bytes: []u8) ?usize {
        var operation = self.begin();
        var count: u32 = undefined;
        if (ReadFile(self.handle, bytes.ptr, @intCast(bytes.len), &count, &operation) != 0) return count;
        if (GetLastError() != error_io_pending) return null;
        return self.finish(&operation, timeout_ms);
    }

    fn write(self: Pipe, bytes: []const u8) bool {
        var operation = self.begin();
        var count: u32 = undefined;
        if (WriteFile(self.handle, bytes.ptr, @intCast(bytes.len), &count, &operation) != 0) return count == bytes.len;
        if (GetLastError() != error_io_pending) return false;
        return self.finish(&operation, timeout_ms) == bytes.len;
    }
};

extern "kernel32" fn CreateNamedPipeW(w.LPCWSTR, u32, u32, u32, u32, u32, u32, ?*anyopaque) callconv(.winapi) Handle;
extern "kernel32" fn CreateFileW(w.LPCWSTR, u32, u32, ?*anyopaque, u32, u32, ?Handle) callconv(.winapi) Handle;
extern "kernel32" fn ConnectNamedPipe(Handle, *Overlapped) callconv(.winapi) i32;
extern "kernel32" fn DisconnectNamedPipe(Handle) callconv(.winapi) i32;
extern "kernel32" fn GetNamedPipeClientProcessId(Handle, *u32) callconv(.winapi) i32;
extern "kernel32" fn GetNamedPipeServerProcessId(Handle, *u32) callconv(.winapi) i32;
extern "kernel32" fn GetFileInformationByHandleEx(Handle, u32, *anyopaque, u32) callconv(.winapi) i32;
extern "kernel32" fn OpenProcess(u32, i32, u32) callconv(.winapi) ?Handle;
extern "kernel32" fn QueryFullProcessImageNameW(Handle, u32, [*]u16, *u32) callconv(.winapi) i32;
extern "kernel32" fn CreateEventW(?*anyopaque, i32, i32, ?w.LPCWSTR) callconv(.winapi) ?Handle;
extern "kernel32" fn SetEvent(Handle) callconv(.winapi) i32;
extern "kernel32" fn ResetEvent(Handle) callconv(.winapi) i32;
extern "kernel32" fn WaitForSingleObject(Handle, u32) callconv(.winapi) u32;
extern "kernel32" fn WaitForMultipleObjects(u32, [*]const Handle, i32, u32) callconv(.winapi) u32;
extern "kernel32" fn ReadFile(Handle, [*]u8, u32, *u32, *Overlapped) callconv(.winapi) i32;
extern "kernel32" fn WriteFile(Handle, [*]const u8, u32, *u32, *Overlapped) callconv(.winapi) i32;
extern "kernel32" fn CancelIoEx(Handle, *Overlapped) callconv(.winapi) i32;
extern "kernel32" fn GetOverlappedResult(Handle, *Overlapped, *u32, i32) callconv(.winapi) i32;
extern "kernel32" fn GetLastError() callconv(.winapi) u32;
extern "advapi32" fn OpenProcessToken(Handle, u32, *Handle) callconv(.winapi) i32;
extern "advapi32" fn OpenThreadToken(Handle, u32, i32, *Handle) callconv(.winapi) i32;
extern "advapi32" fn ImpersonateNamedPipeClient(Handle) callconv(.winapi) i32;
extern "advapi32" fn RevertToSelf() callconv(.winapi) i32;
extern "advapi32" fn GetTokenInformation(Handle, u32, *anyopaque, u32, *u32) callconv(.winapi) i32;
extern "advapi32" fn EqualSid(*anyopaque, *anyopaque) callconv(.winapi) i32;
extern "user32" fn AllowSetForegroundWindow(u32) callconv(.winapi) i32;

test "local routing accepts a decoded path only for its configuration directory" {
    const t = std.testing;
    var config = t.tmpDir(.{});
    defer config.cleanup();
    var other = t.tmpDir(.{});
    defer other.cleanup();
    var text = try ui.FakeText.init(t.allocator);
    defer text.deinit();
    const View = struct {
        fn draw(_: *@This(), _: *ui.Context) void {}
    };
    var view: View = .{};
    var window: ui.platform.Window = undefined;
    try window.init(t.allocator, text.system(), ui.View.init(&view, View.draw), .{ .visible = false, .gpu = null });
    defer window.deinit();
    var listener: Listener = .{};
    try listener.init(&window, t.io, config.dir);
    defer listener.deinit();
    try t.expect(!forward(t.allocator, t.io, config.dir, "\\relative-to-drive"));
    const path = "C:\\folder with spaces\\甲.txt";
    try t.expect(!forward(t.allocator, t.io, other.dir, path));
    try t.expect(forward(t.allocator, t.io, config.dir, path));
    var storage: [max_path]u8 = undefined;
    try t.expectEqualStrings(path, listener.take(&storage).?);
    try t.expect(listener.take(&storage) == null);
}
