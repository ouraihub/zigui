//! The UI exchanges input events and screen snapshots with the workers, never pipe I/O.
const std = @import("std");
const base = @import("zigui_base");
const builtin = @import("builtin");
const native = @import("terminal_win32.zig");
const directory = @import("terminal_directory.zig");
const vt = @import("terminal_vt.zig");
const contract = @import("autocode_terminal_contract");
const settings = @import("autocode_settings_contract");
const w = std.os.windows;

pub const Terminal = struct {
    pub const max_input_bytes = 8 * 1024;
    pub const Options = struct {
        size: contract.Size = .{},
        cwd: ?[]const u8 = null,
        /// The workspace tree is excluded from shell name lookup, even with a different child cwd.
        workspace_root: ?[]const u8 = null,
        shell: settings.Terminal.Shell = .system,
        env: []const settings.Terminal.Variable = &.{},
        /// Detected Windows virtual environment root, applied only to the child environment.
        venv: ?[]const u8 = null,
        prefs: settings.Terminal = .{},
        /// If absent, inherit the process environment before applying overrides.
        base_env: ?*const std.process.Environ.Map = null,
    };
    pub const Snapshot = struct {
        screen: contract.Screen,
        running: bool,
    };

    const pipe_chunk_size = 4096;
    const Work = union(enum) { resize: contract.Size, write: []const u8, idle };

    gpa: std.mem.Allocator,
    io: std.Io,
    waker: base.Waker,
    stop: w.HANDLE,
    request: w.HANDLE,
    worker: std.Thread,
    /// Resolved executable basename; owned until deinit, even after the child exits.
    shell_name: []const u8,
    cwd_name: contract.Title = .{},

    // Engine and writer FIFO share the lock; never hold it across pipe/process I/O or wakeups.
    mutex: std.Io.Mutex = .init,
    engine: vt.Engine,
    running: bool = true,
    wanted_size: contract.Size,

    /// Options only borrow their inputs during start. Keep `waker` and `io` live through deinit.
    pub fn start(gpa: std.mem.Allocator, io: std.Io, options: Options, waker: base.Waker) !*Terminal {
        if (comptime builtin.os.tag != .windows) return error.UnsupportedPlatform;
        var launch = options;
        launch.size = vt.normalizeSize(options.size);
        const self = try gpa.create(Terminal);
        errdefer gpa.destroy(self);
        const stop = try native.event(true);
        errdefer w.CloseHandle(stop);
        const request = try native.event(false);
        errdefer w.CloseHandle(request);

        self.* = .{
            .gpa = gpa,
            .io = io,
            .waker = waker,
            .stop = stop,
            .request = request,
            .worker = undefined,
            .shell_name = undefined,
            .cwd_name = directory.leaf(launch.cwd orelse ""),
            .engine = try vt.Engine.initWithPrefs(launch.size, launch.prefs),
            .wanted_size = launch.size,
        };
        errdefer self.engine.deinit();
        const session = try native.Session.start(gpa, io, launch);
        self.shell_name = session.shell_name;
        errdefer gpa.free(self.shell_name);
        var reader: ?std.Thread = null;
        errdefer {
            if (reader == null) w.CloseHandle(session.output);
            session.close();
            if (reader) |thread| thread.join();
        }
        reader = try std.Thread.spawn(.{}, readOutput, .{ self, session.output });
        self.worker = try std.Thread.spawn(.{}, run, .{ self, session, reader.?, launch.size });
        return self;
    }

    /// Stops the whole process job and joins both workers before freeing the session.
    pub fn deinit(self: *Terminal) void {
        native.signal(self.stop);
        self.worker.join();
        w.CloseHandle(self.request);
        w.CloseHandle(self.stop);
        self.engine.deinit();
        self.gpa.free(self.shell_name);
        self.gpa.destroy(self);
    }

    /// Copies the screen into caller storage (use contract.max_cells for any size).
    pub fn snapshot(self: *Terminal, buffer: []contract.Cell) Snapshot {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return .{ .screen = self.engine.snapshot(buffer, null), .running = self.running };
    }

    pub fn directoryName(self: *Terminal) contract.Title {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.cwd_name;
    }

    /// Applies live decoder preferences; no borrowed setting is retained.
    pub fn setPrefs(self: *Terminal, prefs: settings.Terminal) void {
        const changed = changed: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            break :changed self.engine.setPrefs(prefs);
        };
        if (changed) self.waker.wake();
    }

    /// Encode immediately using the current terminal modes, then write asynchronously.
    /// Text and paste cannot submit a command; paste is single-line even in bracketed mode.
    pub fn send(self: *Terminal, input: contract.Input) !void {
        try validateInput(input);
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (!self.running) return error.TerminalStopped;
            self.engine.input(input) catch |err| switch (err) {
                error.OutputFull => return error.TerminalQueueFull,
                error.OutOfMemory => return error.OutOfMemory,
            };
        }
        native.signal(self.request);
        if (input == .mouse and input.mouse.action == .wheel) self.waker.wake();
    }

    /// Coalesce requests on the worker; resize both the decoder and ConPTY.
    pub fn resize(self: *Terminal, size: contract.Size) void {
        const normalized = vt.normalizeSize(size);
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (!self.running or std.meta.eql(self.wanted_size, normalized)) return;
            self.wanted_size = normalized;
        }
        native.signal(self.request);
    }

    /// Scrolls local history only. Positive deltas move toward older lines.
    pub fn scroll(self: *Terminal, delta: i32) void {
        if (delta == 0) return;
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.engine.scroll(delta);
        }
        self.waker.wake();
    }

    fn take(self: *Terminal, applied: contract.Size, buffer: []u8) !Work {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (!std.meta.eql(self.wanted_size, applied)) {
            // ConPTY may repaint before ResizePseudoConsole returns. Decode at the new size first.
            try self.engine.resize(self.wanted_size);
            return .{ .resize = self.wanted_size };
        }
        const pending = self.engine.output();
        const len = @min(buffer.len, pending.len);
        if (len == 0) return .idle;
        @memcpy(buffer[0..len], pending[0..len]);
        self.engine.consumeOutput(len);
        return .{ .write = buffer[0..len] };
    }

    fn feed(self: *Terminal, bytes: []const u8) !bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.engine.feed(bytes);
        return self.engine.output().len != 0;
    }

    fn readOutput(self: *Terminal, pipe: w.HANDLE) void {
        defer w.CloseHandle(pipe);
        var raw: [pipe_chunk_size]u8 = undefined;
        while (native.read(pipe, &raw)) |bytes| {
            // If replies cannot be queued, terminate rather than strand the shell waiting for them.
            if (self.feed(bytes) catch break) native.signal(self.request);
            self.waker.wake();
        }
    }

    fn run(self: *Terminal, session: native.Session, reader: std.Thread, initial_size: contract.Size) void {
        const read_thread = reader.getHandle();
        const conditions = [_]w.HANDLE{ self.stop, session.process, read_thread, self.request };
        var buffer: [pipe_chunk_size]u8 = undefined;
        var applied = initial_size;
        // Sample only our own shell, off the UI thread and at a bounded rate.
        const refresh_ms = 500;
        var next_refresh: i96 = 0;
        input: while (true) {
            const now = std.Io.Timestamp.now(self.io, .awake).nanoseconds;
            if (now >= next_refresh) {
                next_refresh = now + refresh_ms * std.time.ns_per_ms;
                if (directory.current(session.process)) |name| {
                    const changed = blk: {
                        self.mutex.lockUncancelable(self.io);
                        defer self.mutex.unlock(self.io);
                        if (std.mem.eql(u8, self.cwd_name.slice(), name.slice())) break :blk false;
                        self.cwd_name = name;
                        break :blk true;
                    };
                    if (changed) self.waker.wake();
                }
            }
            switch (native.wait(&conditions, refresh_ms)) {
                native.wait_timeout => continue,
                3 => {},
                else => break,
            }
            while (true) {
                // Neither a flood of writes nor resize requests may starve shutdown.
                if (native.wait(conditions[0..3], 0) != native.wait_timeout) break :input;
                switch (self.take(applied, &buffer) catch break :input) {
                    .resize => |size| {
                        if (!session.resize(size)) break :input;
                        self.waker.wake();
                        applied = size;
                    },
                    .write => |bytes| if (!session.write(bytes, self.stop, read_thread)) break :input,
                    .idle => break,
                }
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
            self.engine.consumeOutput(self.engine.output().len);
        }
        self.waker.wake();
    }
};

fn validateInput(input: contract.Input) !void {
    switch (input) {
        .text, .paste => |text| {
            if (text.len > Terminal.max_input_bytes) return error.TerminalInputTooLong;
            const view = std.unicode.Utf8View.init(text) catch return error.InvalidTerminalInput;
            var it = view.iterator();
            while (it.nextCodepoint()) |cp| if (contract.isControl(cp)) return error.InvalidTerminalInput;
        },
        .character => |char| {
            const cp = char.value;
            if (!std.unicode.utf8ValidCodepoint(cp) or contract.isControl(cp)) return error.InvalidTerminalInput;
        },
        .key, .mouse => {},
    }
}

fn screenContains(screen: contract.Screen, text: []const u8) bool {
    const cols: usize = screen.size.cols;
    if (text.len > cols) return false;
    for (0..screen.size.rows) |row| {
        const cells = screen.cells[row * cols ..][0..cols];
        for (0..cols - text.len + 1) |col| {
            for (cells[col..][0..text.len], text) |cell, byte| {
                if (cell.chars[0] != byte) break;
            } else return true;
        }
    }
    return false;
}

test "Windows terminal edits live input, resizes, runs commands in an isolated cwd and env, and observes shell exit" {
    if (comptime builtin.os.tag != .windows) return error.WindowsTargetRequired;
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
    try tmp.dir.createDir(t.io, "title-child", .default_dir);
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    try env.put("ZIGUI_CONPTY_TEST", "original");
    try env.put("PROMPT", "$G");
    const initial_size: contract.Size = .{ .cols = 80, .rows = 24 };
    const resized: contract.Size = .{ .cols = 92, .rows = 28 };
    const terminal = try Terminal.start(t.allocator, t.io, .{
        .size = initial_size,
        .cwd = cwd,
        .prefs = .{ .max_scroll_history_lines = 0, .blinking = .off },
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
    var buffer: [@as(usize, resized.cols) * resized.rows]contract.Cell = undefined;
    try t.expectEqual(initial_size, terminal.snapshot(&buffer).screen.size);
    try t.expectError(error.InvalidTerminalInput, terminal.send(.{ .paste = "echo one\recho two" }));
    try t.expectError(error.InvalidTerminalInput, terminal.send(.{ .text = "\x1b[A" }));

    // The expected output is not a substring of the command, which cmd echoes.
    const command = "for %i in (zigui-conpty) do @echo %i-echo-ok";
    const marker = "zigui-conpty-echo-ok";
    const enter: contract.Input = .{ .key = .{ .value = .enter, .mods = .{} } };
    try terminal.send(.{ .text = command });
    try terminal.send(.{ .character = .{ .value = 'x', .mods = .{} } });
    const deadline = std.Io.Timestamp.now(t.io, .awake).nanoseconds + 10 * std.time.ns_per_s;
    var phase: enum { typing, editing, command_output, resizing, exiting } = .typing;
    while (true) {
        const result = terminal.snapshot(&buffer);
        if (!result.running) {
            try t.expect(phase == .exiting);
            try t.expectEqualStrings("cmd.exe", terminal.shell_name);
            try t.expectEqual(0, result.screen.history_len);
            try t.expectError(error.TerminalStopped, terminal.send(.{ .text = "echo should not run" }));
            break;
        }
        switch (phase) {
            .typing => if (screenContains(result.screen, command ++ "x")) {
                try t.expect(!screenContains(result.screen, marker));
                try terminal.send(.{ .key = .{ .value = .backspace, .mods = .{} } });
                phase = .editing;
            },
            .editing => if (screenContains(result.screen, command) and !screenContains(result.screen, command ++ "x")) {
                try t.expect(!screenContains(result.screen, marker));
                try terminal.send(enter);
                try terminal.send(.{ .paste = "type cwd-probe.txt" });
                try terminal.send(enter);
                try terminal.send(.{ .text = "echo !ZIGUI_CONPTY_TEST!" });
                try terminal.send(enter);
                try terminal.send(.{ .text = "title zigui-conpty-title" });
                try terminal.send(enter);
                try terminal.send(.{ .text = "cd title-child" });
                try terminal.send(enter);
                phase = .command_output;
            },
            .command_output => if (screenContains(result.screen, marker) and
                screenContains(result.screen, "zigui-cwd-ok") and screenContains(result.screen, "zigui-env-ok") and
                std.mem.endsWith(u8, result.screen.title.slice(), "zigui-conpty-title") and
                std.mem.eql(u8, terminal.directoryName().slice(), "title-child"))
            {
                terminal.setPrefs(.{ .max_scroll_history_lines = 0, .blinking = .on });
                terminal.resize(resized);
                phase = .resizing;
            },
            .resizing => if (std.meta.eql(result.screen.size, resized)) {
                try t.expectEqual(@as(usize, resized.cols) * resized.rows, result.screen.cells.len);
                if (result.screen.cursor) |cursor| try t.expect(cursor.blink);
                try terminal.send(.{ .text = "exit" });
                try terminal.send(enter);
                phase = .exiting;
            },
            .exiting => {},
        }
        const remaining = deadline - std.Io.Timestamp.now(t.io, .awake).nanoseconds;
        if (remaining <= 0 or native.wait(&.{ready}, @intCast(@divTrunc(remaining + std.time.ns_per_ms - 1, std.time.ns_per_ms))) != 0)
            return error.TerminalTestTimedOut;
    }
}

test {
    _ = native;
    _ = vt;
}
