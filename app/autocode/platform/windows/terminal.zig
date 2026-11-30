//! An explicitly opened Windows shell session. The UI exchanges bounded line input and
//! text snapshots with the workers; it never reads or writes the pseudoconsole pipes.
const std = @import("std");
const base = @import("zigui_base");
const builtin = @import("builtin");
const native = @import("terminal_win32.zig");
const output = @import("terminal_output.zig");
const contract = @import("autocode_settings_contract");
const w = std.os.windows;

pub const Snapshot = Terminal.Snapshot;

pub const Terminal = struct {
    pub const snapshot_capacity = output.capacity;
    pub const max_line_bytes = 4095;
    pub const Options = struct {
        cwd: ?[]const u8 = null,
        /// The workspace tree is excluded from shell name lookup, even with a different child cwd.
        workspace_root: ?[]const u8 = null,
        shell: contract.Terminal.Shell = .system,
        env: []const contract.Terminal.Variable = &.{},
        /// If absent, inherit the process environment before applying overrides.
        base_env: ?*const std.process.Environ.Map = null,
    };
    pub const Snapshot = struct {
        text: []const u8 = "",
        running: bool = false,
    };

    const Command = struct { bytes: [max_line_bytes + 1]u8, len: usize };
    const queue_capacity = 8;

    gpa: std.mem.Allocator,
    io: std.Io,
    waker: base.Waker,
    stop: w.HANDLE,
    request: w.HANDLE,
    worker: std.Thread,
    /// Resolved executable basename; owned until deinit, even after the child exits.
    shell_name: []const u8,

    // No pipe I/O, process operations, allocations or callbacks while holding this lock.
    mutex: std.Io.Mutex = .init,
    history: output.Transcript = .{},
    running: bool = true,
    commands: [queue_capacity]Command = undefined,
    head: usize = 0,
    count: usize = 0,

    /// Options only borrow their inputs during start. Keep `waker` and `io` live through deinit.
    pub fn start(gpa: std.mem.Allocator, io: std.Io, options: Options, waker: base.Waker) !*Terminal {
        if (comptime builtin.os.tag != .windows) return error.UnsupportedPlatform;
        const self = try gpa.create(Terminal);
        errdefer gpa.destroy(self);
        const stop = try native.event(true);
        errdefer w.CloseHandle(stop);
        const request = try native.event(false);
        errdefer w.CloseHandle(request);

        const session = try native.Session.start(gpa, io, options);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .waker = waker,
            .stop = stop,
            .request = request,
            .worker = undefined,
            .shell_name = session.shell_name,
        };
        errdefer gpa.free(self.shell_name);
        var reader: ?std.Thread = null;
        errdefer {
            if (reader == null) w.CloseHandle(session.output);
            session.close();
            if (reader) |thread| thread.join();
        }
        reader = try std.Thread.spawn(.{}, readOutput, .{ self, session.output });
        self.worker = try std.Thread.spawn(.{}, run, .{ self, session, reader.? });
        return self;
    }

    /// Stops the whole process job and joins both workers before freeing the session.
    pub fn deinit(self: *Terminal) void {
        native.signal(self.stop);
        self.worker.join();
        w.CloseHandle(self.request);
        w.CloseHandle(self.stop);
        self.gpa.free(self.shell_name);
        self.gpa.destroy(self);
    }

    /// Copies the most recent plain UTF-8 text into caller-owned storage. The result
    /// borrows `buffer`; prior snapshots remain unchanged when new output arrives.
    pub fn snapshot(self: *Terminal, buffer: []u8) Terminal.Snapshot {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return .{ .text = self.history.copyTail(buffer), .running = self.running };
    }

    /// Queues exactly one UTF-8 line, with Enter supplied by the worker. Empty input
    /// sends Enter. Pasted control characters and multiline input are rejected.
    pub fn send(self: *Terminal, line: []const u8) error{ TerminalLineTooLong, InvalidTerminalInput, TerminalStopped, TerminalQueueFull }!void {
        if (line.len > max_line_bytes) return error.TerminalLineTooLong;
        const view = std.unicode.Utf8View.init(line) catch return error.InvalidTerminalInput;
        var it = view.iterator();
        while (it.nextCodepoint()) |cp| if (output.isControl(cp)) return error.InvalidTerminalInput;
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (!self.running) return error.TerminalStopped;
            if (self.count == queue_capacity) return error.TerminalQueueFull;
            const item = &self.commands[(self.head + self.count) % queue_capacity];
            @memcpy(item.bytes[0..line.len], line);
            item.bytes[line.len] = '\r';
            item.len = line.len + 1;
            self.count += 1;
        }
        native.signal(self.request);
    }

    fn take(self: *Terminal, buffer: *[max_line_bytes + 1]u8) []const u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.count == 0) return buffer[0..0];
        const item = &self.commands[self.head];
        @memcpy(buffer[0..item.len], item.bytes[0..item.len]);
        self.head = (self.head + 1) % queue_capacity;
        self.count -= 1;
        return buffer[0..item.len];
    }

    fn publish(self: *Terminal, text: []const u8) void {
        if (text.len == 0) return;
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.history.append(text);
        }
        self.waker.wake();
    }

    fn readOutput(self: *Terminal, pipe: w.HANDLE) void {
        defer w.CloseHandle(pipe);
        var decoder: output.Decoder = .{};
        var raw: [output.read_size]u8 = undefined;
        var clean: output.Decoder.Buffer = undefined;
        while (native.read(pipe, &raw)) |bytes| self.publish(decoder.decode(bytes, &clean));
        self.publish(decoder.finish());
    }

    fn run(self: *Terminal, session: native.Session, reader: std.Thread) void {
        const read_thread = reader.getHandle();
        const conditions = [_]w.HANDLE{ self.stop, session.process, read_thread, self.request };
        var buffer: [max_line_bytes + 1]u8 = undefined;
        input: while (native.wait(&conditions, native.infinite) == 3) {
            while (true) {
                const bytes = self.take(&buffer);
                if (bytes.len == 0) break;
                // A flood of queued lines must not starve exit or shutdown.
                if (native.wait(conditions[0..3], 0) != native.wait_timeout or
                    !session.write(bytes, self.stop, read_thread)) break :input;
            }
        }
        // Keep draining while ClosePseudoConsole flushes its last output. Joining the
        // reader before closing the pseudoconsole would deadlock with its pending read.
        session.close();
        reader.join();
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.running = false;
            self.count = 0;
        }
        self.waker.wake();
    }
};

test "Windows terminal uses child cwd and isolated env, runs commands, and observes shell exit" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;
    const t = std.testing;
    const Wake = struct {
        fn wake(ptr: *anyopaque) void {
            native.signal(ptr);
        }
    };
    const ready = try native.event(false);
    defer w.CloseHandle(ready);
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var path: [w.PATH_MAX_WIDE * 3]u8 = undefined;
    const cwd = path[0..try tmp.dir.realPath(t.io, &path)];
    try tmp.dir.writeFile(t.io, .{ .sub_path = "cwd-probe.txt", .data = "zigui-cwd-ok\r\n" });
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    try env.put("ZIGUI_CONPTY_TEST", "original");
    const terminal = try Terminal.start(t.allocator, t.io, .{
        .cwd = cwd,
        .shell = .{ .program = .{ .program = "CMD", .args = &.{ "/d", "/v:on" } } },
        .base_env = &env,
        .env = &.{.{ .name = "zigui_conpty_test", .value = "zigui-env-ok" }},
    }, .{
        .ptr = ready,
        .wakeFn = Wake.wake,
    });
    defer terminal.deinit();
    try t.expectEqualStrings("cmd.exe", terminal.shell_name);
    try t.expectEqualStrings("original", env.get("ZIGUI_CONPTY_TEST").?);
    try t.expectError(error.InvalidTerminalInput, terminal.send("echo one\recho two"));
    try t.expectError(error.InvalidTerminalInput, terminal.send("\x1b[A"));
    // The expected output is not a substring of the submitted text, which cmd echoes.
    try terminal.send("for %i in (zigui-conpty) do @echo %i-echo-ok");
    try terminal.send("type cwd-probe.txt");
    try terminal.send("echo !ZIGUI_CONPTY_TEST!");
    const deadline = std.Io.Timestamp.now(t.io, .awake).nanoseconds + 7 * std.time.ns_per_s;
    var echo_seen = false;
    var buffer: [Terminal.snapshot_capacity]u8 = undefined;
    while (true) {
        const result = terminal.snapshot(&buffer);
        if (!echo_seen and std.mem.find(u8, result.text, "zigui-conpty-echo-ok") != null and
            std.mem.find(u8, result.text, "zigui-cwd-ok") != null and
            std.mem.find(u8, result.text, "zigui-env-ok") != null)
        {
            echo_seen = true;
            try terminal.send("exit");
        }
        if (!result.running) {
            try t.expect(echo_seen);
            try t.expectEqualStrings("cmd.exe", terminal.shell_name);
            try t.expect(std.unicode.utf8ValidateSlice(result.text));
            try t.expectError(error.TerminalStopped, terminal.send("echo should not run"));
            break;
        }
        const remaining = deadline - std.Io.Timestamp.now(t.io, .awake).nanoseconds;
        if (remaining <= 0 or native.wait(&.{ready}, @intCast(@divTrunc(remaining + std.time.ns_per_ms - 1, std.time.ns_per_ms))) != 0)
            return error.TerminalTestTimedOut;
    }
}

test {
    _ = output;
    _ = native;
}
