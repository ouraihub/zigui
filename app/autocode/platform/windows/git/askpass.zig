//! Credential prompts for git. The same executable runs as GIT_ASKPASS / SSH_ASKPASS: it relays
//! the prompt over a private, local-only named pipe to the window that started git, then prints
//! the answer. Answers are never logged and are wiped after use.
const std = @import("std");
const w = std.os.windows;
const Handle = w.HANDLE;
const Waker = @import("zigui_base").Waker;

pub const env_name = "AUTOCODE_ASKPASS_PIPE";
pub const max_message = 4096;
const prefix = "\\\\.\\pipe\\autocode-askpass-";
const Name = [prefix.len + 32:0]u16;

/// One question from git. `text` is sanitized for display.
pub const Prompt = struct {
    text: [max_message]u8 = undefined,
    len: usize = 0,
    secret: bool = true,

    pub fn slice(self: *const Prompt) []const u8 {
        return self.text[0..self.len];
    }
};

pub const Server = struct {
    pipe: Handle,
    stop: Handle,
    /// Signaled by the UI thread when `reply` is ready.
    replied: Handle,
    io_event: Handle,
    name_utf8: [prefix.len + 32]u8,
    waker: ?Waker,
    thread: std.Thread = undefined,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    pending: ?Prompt = null,
    reply: ?Reply = null,
    canceled_by_user: bool = false,
    /// Test-only: accept clients whose image differs from this process.
    check_client: bool = true,

    const Reply = struct { bytes: [max_message]u8 = undefined, len: usize = 0, cancel: bool };

    /// Heap-allocated so the listener thread keeps a stable pointer.
    pub fn create(gpa: std.mem.Allocator, io: std.Io, waker: ?Waker) !*Server {
        var random: [16]u8 = undefined;
        try io.randomSecure(&random);
        const hex = std.fmt.bytesToHex(random, .lower);
        var wide: Name = undefined;
        for (prefix, 0..) |byte, i| wide[i] = byte;
        for (hex, prefix.len..) |byte, i| wide[i] = byte;
        wide[wide.len] = 0;
        // Owner rights only: no other account, and no remote client, can connect.
        var descriptor: ?*anyopaque = null;
        if (ConvertStringSecurityDescriptorToSecurityDescriptorW(std.unicode.utf8ToUtf16LeStringLiteral("D:P(A;;GA;;;OW)"), 1, &descriptor, null) == 0)
            return error.AskpassUnavailable;
        defer _ = LocalFree(descriptor);
        var attributes: w.SECURITY_ATTRIBUTES = .{ .nLength = @sizeOf(w.SECURITY_ATTRIBUTES), .lpSecurityDescriptor = descriptor, .bInheritHandle = .FALSE };
        const pipe = CreateNamedPipeW(&wide, pipe_access_duplex | file_flag_overlapped | file_flag_first_pipe_instance, pipe_type_message | pipe_readmode_message | pipe_reject_remote_clients, 1, max_message, max_message, 0, &attributes);
        if (pipe == w.INVALID_HANDLE_VALUE) return error.AskpassUnavailable;
        errdefer w.CloseHandle(pipe);
        const stop = try event();
        errdefer w.CloseHandle(stop);
        const replied = try event();
        errdefer w.CloseHandle(replied);
        const io_event = try event();
        errdefer w.CloseHandle(io_event);
        const self = try gpa.create(Server);
        errdefer gpa.destroy(self);
        self.* = .{ .io = io, .pipe = pipe, .stop = stop, .replied = replied, .io_event = io_event, .name_utf8 = undefined, .waker = waker };
        @memcpy(self.name_utf8[0..prefix.len], prefix);
        @memcpy(self.name_utf8[prefix.len..], &hex);
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        return self;
    }

    pub fn destroy(self: *Server, gpa: std.mem.Allocator) void {
        _ = SetEvent(self.stop);
        self.thread.join();
        w.CloseHandle(self.pipe);
        w.CloseHandle(self.stop);
        w.CloseHandle(self.replied);
        w.CloseHandle(self.io_event);
        if (self.reply) |*reply| std.crypto.secureZero(u8, &reply.bytes);
        gpa.destroy(self);
    }

    pub fn name(self: *const Server) []const u8 {
        return &self.name_utf8;
    }

    /// UI thread: the open question, copied so the caller can draw it.
    pub fn prompt(self: *Server) ?Prompt {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return if (self.reply == null) self.pending else null;
    }

    pub fn answer(self: *Server, text: []const u8) void {
        self.respond(text, false);
    }

    pub fn cancel(self: *Server) void {
        self.respond("", true);
    }

    pub fn canceledByUser(self: *Server) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.canceled_by_user;
    }

    fn respond(self: *Server, text: []const u8, cancel_prompt: bool) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.pending == null or self.reply != null) return;
        var reply: Reply = .{ .cancel = cancel_prompt };
        reply.len = @min(text.len, reply.bytes.len);
        @memcpy(reply.bytes[0..reply.len], text[0..reply.len]);
        self.reply = reply;
        if (cancel_prompt) self.canceled_by_user = true;
        _ = SetEvent(self.replied);
    }

    fn run(self: *Server) void {
        while (WaitForSingleObject(self.stop, 0) != 0) {
            if (!self.connect()) return;
            self.serve();
            _ = DisconnectNamedPipe(self.pipe);
        }
    }

    fn serve(self: *Server) void {
        var pid: u32 = 0;
        if (GetNamedPipeClientProcessId(self.pipe, &pid) == 0) return;
        if (self.check_client and !sameImage(pid)) return;
        var bytes: [max_message]u8 = undefined;
        const n = self.transfer(.read, &bytes) orelse return;
        var question: Prompt = .{};
        question.len = sanitize(bytes[0..n], &question.text);
        question.secret = secretPrompt(question.slice());
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            // A previous cancel ends the run; further prompts are refused, not shown.
            if (self.canceled_by_user) return;
            self.pending = question;
            self.reply = null;
        }
        _ = ResetEvent(self.replied);
        if (self.waker) |waker| waker.wake();
        const handles = [2]Handle{ self.replied, self.stop };
        const signaled = WaitForMultipleObjects(2, &handles, 0, std.math.maxInt(u32));
        self.mutex.lockUncancelable(self.io);
        var reply = self.reply orelse Reply{ .cancel = true };
        self.pending = null;
        if (self.reply) |*stored| std.crypto.secureZero(u8, &stored.bytes);
        self.reply = null;
        self.mutex.unlock(self.io);
        defer std.crypto.secureZero(u8, &reply.bytes);
        if (signaled != 0 or reply.cancel) {
            _ = self.transfer(.write, @constCast(""));
            return;
        }
        // Prefix "1" distinguishes an empty answer from a cancel.
        var message: [max_message + 1]u8 = undefined;
        defer std.crypto.secureZero(u8, &message);
        message[0] = '1';
        @memcpy(message[1..][0..reply.len], reply.bytes[0..reply.len]);
        _ = self.transfer(.write, message[0 .. reply.len + 1]);
        // Wait for the helper to consume the reply before disconnecting.
        var ack: [1]u8 = undefined;
        _ = self.transfer(.read, &ack);
    }

    const Op = enum { read, write };

    fn transfer(self: *Server, op: Op, bytes: []u8) ?usize {
        var overlapped: Overlapped = .{ .event = self.io_event };
        _ = ResetEvent(self.io_event);
        var count: u32 = 0;
        const ok = switch (op) {
            .read => ReadFile(self.pipe, bytes.ptr, @intCast(bytes.len), &count, &overlapped),
            .write => WriteFile(self.pipe, bytes.ptr, @intCast(bytes.len), &count, &overlapped),
        };
        if (ok != 0) return count;
        if (GetLastError() != error_io_pending) return null;
        return self.finish(&overlapped, 30_000);
    }

    fn connect(self: *Server) bool {
        var overlapped: Overlapped = .{ .event = self.io_event };
        _ = ResetEvent(self.io_event);
        if (ConnectNamedPipe(self.pipe, &overlapped) != 0) return true;
        return switch (GetLastError()) {
            error_pipe_connected => true,
            error_io_pending => self.finish(&overlapped, std.math.maxInt(u32)) != null,
            // The client closed before ConnectNamedPipe; serve() sees a read failure.
            error_no_data => true,
            else => false,
        };
    }

    fn finish(self: *Server, overlapped: *Overlapped, ms: u32) ?usize {
        const handles = [2]Handle{ self.io_event, self.stop };
        const signaled = WaitForMultipleObjects(2, &handles, 0, ms);
        var count: u32 = 0;
        if (signaled == 0) return if (GetOverlappedResult(self.pipe, overlapped, &count, 0) != 0) count else null;
        _ = CancelIoEx(self.pipe, overlapped);
        _ = GetOverlappedResult(self.pipe, overlapped, &count, 1);
        return null;
    }
};

/// Helper mode, run before any other startup work. Returns the process exit code.
pub fn helper(pipe_name: []const u8, args: []const []const u8) u8 {
    var question: [max_message]u8 = undefined;
    var len: usize = 0;
    for (args, 0..) |arg, i| {
        if (i != 0 and len < question.len) {
            question[len] = ' ';
            len += 1;
        }
        const n = @min(arg.len, question.len - len);
        @memcpy(question[len..][0..n], arg[0..n]);
        len += n;
    }
    var answer: [max_message + 1]u8 = undefined;
    defer std.crypto.secureZero(u8, &answer);
    const n = ask(pipe_name, question[0..len], &answer, true) orelse return 1;
    if (n == 0 or answer[0] != '1') return 1;
    const out = GetStdHandle(std_output_handle) orelse return 1;
    answer[n] = '\n';
    var written: u32 = 0;
    return if (WriteFile(out, answer[1..].ptr, @intCast(n), &written, null) != 0 and written == n) 0 else 1;
}

/// Client side: sends one prompt and returns the reply length (first byte '1' = answered).
fn ask(pipe_name: []const u8, question: []const u8, reply: []u8, check_server: bool) ?usize {
    if (!std.mem.startsWith(u8, pipe_name, prefix) or pipe_name.len != prefix.len + 32) return null;
    var name: Name = undefined;
    for (pipe_name, 0..) |byte, i| name[i] = byte;
    name[name.len] = 0;
    // Identification-only QoS: the server cannot impersonate this helper.
    const pipe = CreateFileW(&name, generic_read | generic_write, 0, null, open_existing, security_sqos_identification, null);
    if (pipe == w.INVALID_HANDLE_VALUE) return null;
    defer w.CloseHandle(pipe);
    var mode: u32 = pipe_readmode_message;
    if (SetNamedPipeHandleState(pipe, &mode, null, null) == 0) return null;
    var pid: u32 = 0;
    if (GetNamedPipeServerProcessId(pipe, &pid) == 0) return null;
    if (check_server and !sameImage(pid)) return null;
    var count: u32 = 0;
    if (WriteFile(pipe, question.ptr, @intCast(question.len), &count, null) == 0 or count != question.len) return null;
    if (ReadFile(pipe, reply.ptr, @intCast(reply.len - 1), &count, null) == 0) return null;
    const n: usize = count;
    _ = WriteFile(pipe, "1", 1, &count, null);
    return n;
}

/// Prompts that ask for a user name or a host-key decision are shown in clear text.
fn secretPrompt(text: []const u8) bool {
    return std.ascii.findIgnoreCase(text, "username") == null and std.ascii.findIgnoreCase(text, "yes/no") == null;
}

/// Control bytes become spaces and invalid UTF-8 becomes '?', so the prompt is safe to draw.
fn sanitize(input: []const u8, out: []u8) usize {
    var len: usize = 0;
    var i: usize = 0;
    while (i < input.len and len < out.len) {
        const size = std.unicode.utf8ByteSequenceLength(input[i]) catch {
            out[len] = '?';
            len += 1;
            i += 1;
            continue;
        };
        if (i + size > input.len or !std.unicode.utf8ValidateSlice(input[i..][0..size]) or len + size > out.len) {
            out[len] = '?';
            len += 1;
            i += 1;
            continue;
        }
        if (size == 1 and (input[i] < 0x20 or input[i] == 0x7f)) {
            out[len] = ' ';
        } else @memcpy(out[len..][0..size], input[i..][0..size]);
        len += if (size == 1) 1 else size;
        i += size;
    }
    return len;
}

/// Same user, session, elevation and executable image as this process.
fn sameImage(pid: u32) bool {
    return @import("../window/routing.zig").sameProcessImage(pid);
}

fn event() !Handle {
    return CreateEventW(null, 1, 0, null) orelse error.AskpassUnavailable;
}

const Overlapped = extern struct {
    internal: usize = 0,
    internal_high: usize = 0,
    offset: u32 = 0,
    offset_high: u32 = 0,
    event: Handle,
};
const pipe_access_duplex = 3;
const pipe_type_message = 4;
const pipe_readmode_message = 2;
const pipe_reject_remote_clients = 8;
const file_flag_overlapped = 0x40000000;
const file_flag_first_pipe_instance = 0x00080000;
const generic_read = 0x80000000;
const generic_write = 0x40000000;
const open_existing = 3;
const security_sqos_identification = 0x00110000;
const std_output_handle: u32 = @bitCast(@as(i32, -11));
const error_io_pending = 997;
const error_no_data = 232;
const error_pipe_connected = 535;

extern "kernel32" fn CreateNamedPipeW(w.LPCWSTR, u32, u32, u32, u32, u32, u32, ?*w.SECURITY_ATTRIBUTES) callconv(.winapi) Handle;
extern "kernel32" fn CreateFileW(w.LPCWSTR, u32, u32, ?*anyopaque, u32, u32, ?Handle) callconv(.winapi) Handle;
extern "kernel32" fn ConnectNamedPipe(Handle, *Overlapped) callconv(.winapi) i32;
extern "kernel32" fn DisconnectNamedPipe(Handle) callconv(.winapi) i32;
extern "kernel32" fn SetNamedPipeHandleState(Handle, ?*u32, ?*u32, ?*u32) callconv(.winapi) i32;
extern "kernel32" fn GetNamedPipeClientProcessId(Handle, *u32) callconv(.winapi) i32;
extern "kernel32" fn GetNamedPipeServerProcessId(Handle, *u32) callconv(.winapi) i32;
extern "kernel32" fn CreateEventW(?*anyopaque, i32, i32, ?w.LPCWSTR) callconv(.winapi) ?Handle;
extern "kernel32" fn SetEvent(Handle) callconv(.winapi) i32;
extern "kernel32" fn ResetEvent(Handle) callconv(.winapi) i32;
extern "kernel32" fn WaitForSingleObject(Handle, u32) callconv(.winapi) u32;
extern "kernel32" fn WaitForMultipleObjects(u32, [*]const Handle, i32, u32) callconv(.winapi) u32;
extern "kernel32" fn WriteFile(Handle, [*]const u8, u32, *u32, ?*Overlapped) callconv(.winapi) i32;
extern "kernel32" fn CancelIoEx(Handle, *Overlapped) callconv(.winapi) i32;
extern "kernel32" fn GetOverlappedResult(Handle, *Overlapped, *u32, i32) callconv(.winapi) i32;
extern "kernel32" fn GetLastError() callconv(.winapi) u32;
extern "kernel32" fn GetStdHandle(u32) callconv(.winapi) ?Handle;
extern "kernel32" fn LocalFree(?*anyopaque) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn ReadFile(Handle, [*]u8, u32, *u32, ?*Overlapped) callconv(.winapi) i32;
extern "advapi32" fn ConvertStringSecurityDescriptorToSecurityDescriptorW(w.LPCWSTR, u32, *?*anyopaque, ?*u32) callconv(.winapi) i32;

test "Git remote askpass relays one prompt, masks passwords, and reports a dismissed prompt" {
    const t = std.testing;
    const server = try Server.create(t.allocator, t.io, null);
    defer server.destroy(t.allocator);
    const Client = struct {
        fn run(name: []const u8, question: []const u8, out: *[max_message + 1]u8, len: *?usize) void {
            // The test runner is the same image, so the server check still applies to it.
            len.* = ask(name, question, out, true);
        }
    };
    var reply: [max_message + 1]u8 = undefined;
    var len: ?usize = null;
    var thread = try std.Thread.spawn(.{}, Client.run, .{ server.name(), "Password for 'https://ada@example.test':\x07", &reply, &len });
    const shown = while (true) {
        if (server.prompt()) |value| break value;
        try t.io.sleep(.fromMilliseconds(5), .awake);
    };
    try t.expectEqualStrings("Password for 'https://ada@example.test': ", shown.slice());
    try t.expect(shown.secret);
    server.answer("s3cret");
    thread.join();
    try t.expectEqualStrings("1s3cret", reply[0..len.?]);
    try t.expect(!server.canceledByUser());

    len = null;
    thread = try std.Thread.spawn(.{}, Client.run, .{ server.name(), "Username for 'https://example.test':", &reply, &len });
    const user = while (true) {
        if (server.prompt()) |value| break value;
        try t.io.sleep(.fromMilliseconds(5), .awake);
    };
    try t.expect(!user.secret);
    server.cancel();
    thread.join();
    try t.expectEqual(@as(?usize, 0), len);
    try t.expect(server.canceledByUser());
    try t.expect(secretPrompt("Enter passphrase for key '/c/k':"));
    try t.expect(!secretPrompt("Are you sure you want to continue connecting (yes/no/[fingerprint])?"));
}
