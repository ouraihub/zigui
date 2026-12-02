//! DAP session worker. Host owns consent and lifecycle; this module owns protocol state.
const std = @import("std");
const base = @import("zigui_base");
const proc = @import("zigui_proc");
const View = @import("autocode_shell").Debugger;
const launch = @import("../../lsp/launch.zig");
const uri = @import("../../lsp/uri.zig");
const files = @import("autocode_project").editor_file;
const wire = @import("debugger_protocol.zig");
const trace = @import("debugger_log.zig");
const tcp = @import("debugger_tcp.zig");
const Io = std.Io;
const Dir = Io.Dir;
const w = std.os.windows;
const Runtime = @import("../../lsp/controller.zig").Runtime;
const E = @import("autocode_settings_contract").editor;
const adapter_option = "--no-lldbinit";
const operation_ms: u64 = 15_000;
const disconnect_ms: u64 = 600;
const Adapter = @import("autocode_shell").Debugger.Adapter;

pub const Plan = struct {
    adapter: launch.Candidate,
    adapter_profile: Adapter,
    target: launch.Candidate,
    source: []const u8,
    details: []const u8,
    env: std.process.Environ.Map,
    granularity: E.debugger.SteppingGranularity,
    port: ?u16,
};

pub const Preparation = struct {
    arena: std.heap.ArenaAllocator = undefined,
    gpa: std.mem.Allocator,
    io: Io,
    waker: base.Waker,
    inode: Io.File.INode,
    root: []const u8,
    source: []const u8,
    target: []const u8,
    line: u31,
    granularity: E.debugger.SteppingGranularity,
    adapter: Adapter = .llvm,
    tcp_timeout: ?u32,
    thread: std.Thread = undefined,
    done: std.atomic.Value(bool) = .init(false),
    result: anyerror!Plan = error.InvalidInput,

    pub fn run(self: *Preparation, runtime: Runtime) void {
        self.result = self.prepare(runtime);
        self.done.store(true, .release);
        self.waker.wake();
    }

    fn pinRoot(self: *const Preparation) !Dir {
        const dir = try Dir.openDirAbsolute(self.io, self.root, .{ .follow_symlinks = false });
        errdefer dir.close(self.io);
        var buffer: [Dir.max_path_bytes]u8 = undefined;
        const info = try dir.stat(self.io);
        if (info.kind != .directory or info.inode != self.inode or !std.mem.eql(u8, self.root, buffer[0..try dir.realPath(self.io, &buffer)]))
            return error.WorkspaceChanged;
        return dir;
    }

    fn prepare(self: *Preparation, runtime: Runtime) !Plan {
        const a = self.arena.allocator();
        const dir = try self.pinRoot();
        defer dir.close(self.io);
        const root = uri.localPath(self.root) orelse return error.InvalidInput;
        const src = try files.read(a, self.io, root, self.source);
        defer a.free(src.bytes);
        if (self.line > 1 + std.mem.count(u8, src.bytes, "\n")) return error.InvalidInput;
        const source = try localJoin(a, root, self.source);
        const target_path = try localJoin(a, self.root, self.target);
        const adapter_name = if (self.adapter == .llvm) "lldb-dap" else "codelldb";
        const adapter = launch.resolve(a, self.io, runtime.env, runtime.config, runtime.exe, adapter_name) catch |err| {
            if (self.adapter == .codelldb and err == error.FileNotFound) return error.CodeLldbNotFound;
            return err;
        };
        const target = try launch.resolve(a, self.io, runtime.env, runtime.config, runtime.exe, target_path);
        if (!uri.within(self.root, target.path) or !w.eqlIgnoreCaseWtf8(target.path, target_path) or
            uri.within(self.root, adapter.path) or !std.unicode.utf8ValidateSlice(adapter.path) or
            !std.unicode.utf8ValidateSlice(target.path)) return error.InvalidInput;
        var env = std.process.Environ.Map.init(a);
        for ([_][]const u8{ "SystemRoot", "WINDIR", "TEMP", "TMP" }) |name| {
            if (runtime.env.get(name)) |value| try env.put(name, value);
        }
        // Older Windows LLDB releases open a console even for internalConsole.
        // Keep it from stealing focus while the adapter owns the debuggee.
        try env.put("LLDB_LAUNCH_INFERIORS_WITHOUT_CONSOLE", "true");
        const port = if (self.adapter == .llvm and self.tcp_timeout != null) blk: {
            const network = try tcp.Runtime.init();
            defer network.deinit();
            break :blk try tcp.choosePort();
        } else null;
        var address_buffer: [40]u8 = undefined;
        const address = if (port) |number| try tcp.address(&address_buffer, number) else null;
        const args = if (address) |value| try a.print("{s} --connection {s}", .{ adapter_option, value }) else if (self.adapter == .llvm) adapter_option else "(none; CodeLLDB stdio)";
        const details = try a.print("Adapter: {s}\nArguments: {s}\nSHA-256: {s}\n\nTarget: {s}\nSHA-256: {s}\n\nWorking directory: {s}\nBreakpoint: {s}:{d}", .{
            adapter.path,                              args, std.fmt.bytesToHex(adapter.sha256, .lower), target.path,
            std.fmt.bytesToHex(target.sha256, .lower), root, source,                                     self.line,
        });
        return .{ .adapter = adapter, .adapter_profile = self.adapter, .target = target, .source = source, .details = details, .env = env, .granularity = self.granularity, .port = port };
    }
};

fn localJoin(a: std.mem.Allocator, root: []const u8, relative: []const u8) ![]const u8 {
    const path = try Dir.path.join(a, &.{ root, relative });
    std.mem.replaceScalar(u8, path, '/', '\\');
    return path;
}

const Transport = struct {
    reader: *Io.Reader,
    writer: *Io.Writer,
    poll: *const fn (?*anyopaque, Io) anyerror!bool,
    context: ?*anyopaque = null,
};

pub const Session = struct {
    p: *const Preparation,
    plan: Plan,
    thread: std.Thread = undefined,
    mutex: Io.Mutex = .init,
    job: ?*proc.Child = null,
    canceled: bool = false,
    stopping: bool = false,
    paused_thread: ?u32 = null,
    pause_requested: bool = false,
    queued_resume: ?struct { thread: u32, action: wire.Resume } = null,
    log: trace.Trace = .{},
    progress: Progress = .{ .status = .starting },

    pub const Progress = struct {
        status: View.Status,
        done: bool = false,
        stopping: bool = false,
        deadline: u64 = 0,
        supports_granularity: bool = false,
        inspection: View.Inspection.Snapshot = .{},
    };

    pub fn snapshot(self: *Session) Progress {
        self.mutex.lockUncancelable(self.p.io);
        defer self.mutex.unlock(self.p.io);
        return self.progress;
    }

    pub fn resumeTarget(self: *Session, action: wire.Resume) void {
        self.mutex.lockUncancelable(self.p.io);
        defer self.mutex.unlock(self.p.io);
        if (self.stopping or self.canceled or self.queued_resume != null) return;
        const thread = self.paused_thread orelse return;
        self.queued_resume = .{ .thread = thread, .action = action };
        self.paused_thread = null;
    }

    pub fn pauseTarget(self: *Session) void {
        self.mutex.lockUncancelable(self.p.io);
        defer self.mutex.unlock(self.p.io);
        if (!self.stopping and !self.canceled and self.progress.status == .running and !self.pause_requested)
            self.pause_requested = true;
    }

    pub fn disconnect(self: *Session) void {
        self.mutex.lockUncancelable(self.p.io);
        defer self.mutex.unlock(self.p.io);
        if (self.stopping or self.canceled) return;
        self.stopping = true;
        self.progress.stopping = true;
        self.progress.deadline = GetTickCount64() + disconnect_ms;
    }

    pub fn join(self: *Session) void {
        self.mutex.lockUncancelable(self.p.io);
        self.canceled = true;
        if (self.job) |child| child.terminate();
        self.mutex.unlock(self.p.io);
        self.thread.join();
    }

    pub fn run(self: *Session) void {
        const status = self.drive() catch |err| @import("debugger.zig").failureForSession(err);
        self.mutex.lockUncancelable(self.p.io);
        self.progress.status = if (self.stopping) .stopped else status;
        self.progress.done = true;
        self.progress.inspection.clearStopped();
        self.mutex.unlock(self.p.io);
        self.p.waker.wake();
    }

    fn spawn(self: *Session) !proc.Child {
        const p = self.p;
        const adapter_pin = try launch.verified(p.gpa, p.io, self.plan.adapter.path, self.plan.adapter.sha256);
        defer adapter_pin.close(p.io);
        self.mutex.lockUncancelable(p.io);
        defer self.mutex.unlock(p.io);
        if (self.canceled or self.stopping) return error.Canceled;
        var address_buffer: [40]u8 = undefined;
        const argv: []const []const u8 = if (self.plan.adapter_profile == .llvm and self.plan.port != null)
            &.{ self.plan.adapter.path, adapter_option, "--connection", try tcp.address(&address_buffer, self.plan.port.?) }
        else if (self.plan.adapter_profile == .llvm)
            &.{ self.plan.adapter.path, adapter_option }
        else
            &.{ self.plan.adapter.path };
        return proc.Child.spawn(p.gpa, .{
            .argv = argv,
            .env = &self.plan.env,
            .cwd = Dir.path.dirname(self.plan.adapter.path) orelse return error.InvalidInput,
        });
    }

    fn drive(self: *Session) !View.Status {
        const p = self.p;
        self.publish(.starting, null, if (p.tcp_timeout) |timeout| operation_ms + timeout else operation_ms);
        const root_pin = try p.pinRoot();
        defer root_pin.close(p.io);
        var target_pin: ?Io.File = try launch.verified(p.gpa, p.io, self.plan.target.path, self.plan.target.sha256);
        defer if (target_pin) |pin| pin.close(p.io);
        var child = try self.spawn();
        defer child.deinit();
        self.mutex.lockUncancelable(p.io);
        self.job = &child;
        const canceled = self.canceled;
        self.mutex.unlock(p.io);
        var stderr: ?std.Thread = null;
        var stdout: ?std.Thread = null;
        defer {
            self.mutex.lockUncancelable(p.io);
            child.terminate();
            self.job = null;
            self.mutex.unlock(p.io);
            if (stderr) |thread| thread.join();
            if (stdout) |thread| thread.join();
            _ = child.waitTimeout(disconnect_ms) catch null;
        }
        if (canceled) return .stopped;
        stderr = try std.Thread.spawn(.{}, drainPipe, .{ p.io, child.stderrFile() });
        var rx_buffer: [8192]u8 = undefined;
        var tx_buffer: [4096]u8 = undefined;
        if (self.plan.port) |port| {
            stdout = try std.Thread.spawn(.{}, drainPipe, .{ p.io, child.stdoutFile() });
            const network = try tcp.Runtime.init();
            defer network.deinit();
            const socket = try tcp.open(p.gpa, p.io, port, child.processId(), p.tcp_timeout.?, stopConnecting, self);
            var connection = tcp.Connection.init(socket, &rx_buffer, &tx_buffer, isCanceled, self);
            defer connection.deinit();
            self.publish(.starting, null, operation_ms);
            return self.driveProtocol(.{ .reader = &connection.reader, .writer = &connection.writer, .poll = pollTcp, .context = &connection }, &target_pin);
        }
        var rx = child.stdoutFile().readerStreaming(p.io, &rx_buffer);
        var tx = child.stdinFile().?.writerStreaming(p.io, &tx_buffer);
        return self.driveProtocol(.{ .reader = &rx.interface, .writer = &tx.interface, .poll = pollChild, .context = &child }, &target_pin);
    }

    fn isCanceled(ctx: *anyopaque) bool {
        const self: *Session = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.p.io);
        defer self.mutex.unlock(self.p.io);
        return self.canceled;
    }

    fn stopConnecting(ctx: *anyopaque) bool {
        const self: *Session = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.p.io);
        defer self.mutex.unlock(self.p.io);
        return self.stopping or self.canceled;
    }

    fn driveProtocol(self: *Session, transport: Transport, target_pin: *?Io.File) !View.Status {
        const p = self.p;
        const scratch = try p.gpa.alloc(u8, wire.max_body);
        defer p.gpa.free(scratch);
        var frames = proc.StdioReader.init(transport.reader, scratch);
        try wire.initialize(p.gpa, transport.writer, p.io, &self.log, if (self.plan.adapter_profile == .llvm) "lldb-dap" else "codelldb");
        var startup: wire.Startup = .{};
        var next: u32 = wire.first_resume;
        var pending: ?wire.PendingResume = null;
        var pause: ?wire.PendingPause = null;
        var threads: ?wire.PendingThreads = null;
        var awaiting_stop = false;
        var stop_sent = false;
        var paused: ?struct { thread: u32, breakpoint: bool } = null;
        var inspect: @import("debugger_inspect.zig").Inspect = .{};
        var output_dirty = false;
        var output_wake: u64 = 0;
        while (true) {
            self.mutex.lockUncancelable(p.io);
            const stop = self.stopping;
            const cancel = self.canceled;
            const queued = self.queued_resume;
            self.queued_resume = null;
            const pause_requested = self.pause_requested;
            self.pause_requested = false;
            self.mutex.unlock(p.io);
            if (cancel) return .stopped;
            if (stop and !stop_sent) {
                try wire.send(p.gpa, transport.writer, next, "disconnect", .{ .terminateDebuggee = true }, p.io, &self.log);
                stop_sent = true;
            } else if (!stop and queued != null and pending == null) {
                if (next >= std.math.maxInt(i32)) return error.InvalidDapMessage;
                const request: wire.PendingResume = .{ .id = next, .action = queued.?.action };
                next += 1;
                pending = request;
                awaiting_stop = request.action != .continue_target;
                paused = null;
                inspect.clear();
                self.updateInspection(&inspect.snapshot, false);
                self.publish(.running, null, operation_ms);
                const granularity = if (startup.supports_stepping_granularity) @tagName(self.plan.granularity) else null;
                try request.sendRequest(p.gpa, transport.writer, p.io, &self.log, queued.?.thread, granularity);
            }
            if (!stop and pause_requested and paused == null and pause == null and pending == null and threads == null and !awaiting_stop and startup.configuration_ok and startup.launch_ok) {
                if (next >= std.math.maxInt(i32)) return error.InvalidDapMessage;
                threads = .{ .id = next };
                next += 1;
                self.publish(.running, null, operation_ms);
                try threads.?.sendRequest(p.gpa, transport.writer, p.io, &self.log);
            }
            if (output_dirty and GetTickCount64() >= output_wake) {
                output_dirty = false;
                output_wake = GetTickCount64() + 80;
                self.updateInspection(&inspect.snapshot, true);
            }
            if (transport.reader.bufferedLen() == 0 and !(try transport.poll(transport.context, p.io))) {
                try p.io.sleep(.fromMilliseconds(25), .awake);
                continue;
            }
            const payload = try frames.next() orelse return error.AdapterExited;
            const parsed = try std.json.parseFromSlice(std.json.Value, p.gpa, payload, .{ .max_value_len = wire.max_body });
            defer parsed.deinit();
            self.log.received(p.io, parsed.value, payload.len);
            const message = try wire.decode(parsed.value);
            if (stop_sent) {
                if (message == .ended or (message == .response and message.response.id == next)) return .stopped;
                continue;
            }
            if (!stop and try inspect.receive(message, p.io, p.gpa, transport.writer, &self.log, &next)) {
                self.updateInspection(&inspect.snapshot, true);
                continue;
            }
            if (!stop and message == .ignore and std.mem.eql(u8, wire.text(wire.field(parsed.value, "event")), "output")) {
                const body = wire.field(parsed.value, "body");
                const category = wire.text(wire.field(body, "category"));
                // Windows LLDB 22 may deliver inferior text as console events.
                if (std.mem.eql(u8, category, "stdout") or std.mem.eql(u8, category, "stderr") or
                    (startup.launch_ok and startup.configuration_ok and std.mem.eql(u8, category, "console")))
                {
                    inspect.snapshot.output(wire.text(wire.field(body, "output")));
                    output_dirty = true;
                }
            }
            const step = try startup.accept(message);
            if (step == .launch) self.setCapabilities(startup.supports_stepping_granularity);
            switch (step) {
                .launch => {
                    const confirmed = try p.pinRoot();
                    defer confirmed.close(p.io);
                    self.mutex.lockUncancelable(p.io);
                    const canceled_launch = self.canceled or self.stopping;
                    self.mutex.unlock(p.io);
                    if (canceled_launch) continue;
                    try wire.send(p.gpa, transport.writer, 2, "launch", .{
                        .program = uri.localPath(self.plan.target.path).?,
                        .cwd = uri.localPath(p.root).?,
                        .console = "internalConsole",
                        .stopOnEntry = false,
                        .disableASLR = false,
                        .disableSTDIO = false,
                        .shellExpandArguments = false,
                        .detachOnError = false,
                        .initCommands = .{"settings set target.load-script-from-symbol-file false"},
                    }, p.io, &self.log);
                },
                .breakpoint => try wire.send(p.gpa, transport.writer, 3, "setBreakpoints", .{ .source = .{ .path = self.plan.source }, .breakpoints = .{.{ .line = p.line }} }, p.io, &self.log),
                .configure => try wire.send(p.gpa, transport.writer, 4, "configurationDone", struct {}{}, p.io, &self.log),
                .ready, .ignore => {},
            }
            if (threads) |request| if (try request.thread(message)) |thread| {
                threads = null;
                if (next >= std.math.maxInt(i32)) return error.InvalidDapMessage;
                pause = .{ .id = next };
                next += 1;
                try pause.?.sendRequest(p.gpa, transport.writer, p.io, &self.log, thread);
            };
            if (pause) |request| if (try request.accept(message)) {
                pause = null;
                awaiting_stop = paused == null;
            };
            if (message == .response and message.response.id == 2) {
                if (target_pin.*) |pin| pin.close(p.io);
                target_pin.* = null;
            }
            if (message == .ended) {
                if (output_dirty) self.updateInspection(&inspect.snapshot, false);
                return if (startup.launch_ok) .ended else error.LaunchFailed;
            }
            if (message == .stopped) {
                paused = .{ .thread = message.stopped.thread, .breakpoint = message.stopped.breakpoint };
                // An independent breakpoint can win the race with a pause reply.
                threads = null;
                pause = null;
                awaiting_stop = false;
            }
            const resumed = if (pending) |request| try request.accept(message) else false;
            if (resumed) pending = null;
            if (startup.configuration_ok and startup.launch_ok and pending == null and
                (step == .ready or message == .stopped or resumed))
            {
                if (paused) |at| {
                    try inspect.stopped(at.thread, p.io, p.gpa, transport.writer, &self.log, &next);
                    self.updateInspection(&inspect.snapshot, false);
                    self.publish(if (at.breakpoint) .breakpoint else .paused, at.thread, 0);
                } else self.publish(.running, null, if (awaiting_stop) operation_ms else 0);
            }
        }
    }

    fn updateInspection(self: *Session, snapshot_value: *const View.Inspection.Snapshot, wake: bool) void {
        self.mutex.lockUncancelable(self.p.io);
        self.progress.inspection = snapshot_value.*;
        self.mutex.unlock(self.p.io);
        if (wake) self.p.waker.wake();
    }

    fn setCapabilities(self: *Session, supports_granularity: bool) void {
        self.mutex.lockUncancelable(self.p.io);
        self.progress.supports_granularity = supports_granularity;
        self.mutex.unlock(self.p.io);
    }

    fn publish(self: *Session, status: View.Status, thread: ?u32, timeout_ms: u64) void {
        self.mutex.lockUncancelable(self.p.io);
        if (!self.stopping and !self.canceled) {
            self.paused_thread = thread;
            self.progress.status = status;
            self.progress.deadline = if (timeout_ms != 0) GetTickCount64() + timeout_ms else 0;
        }
        self.mutex.unlock(self.p.io);
        self.p.waker.wake();
    }
};

fn pollChild(ctx: ?*anyopaque, io: Io) !bool {
    const child: *proc.Child = @ptrCast(@alignCast(ctx.?));
    var bytes: u32 = 0;
    if (!PeekNamedPipe(child.stdoutFile().handle, null, 0, null, &bytes, null).toBool()) return error.AdapterExited;
    if (bytes == 0) return (try child.waitTimeout(0)) != null;
    _ = io;
    return true;
}

fn pollTcp(ctx: ?*anyopaque, _: Io) !bool {
    return tcp.Connection.ready(ctx.?);
}

fn drainPipe(io: Io, file: Io.File) void {
    var scratch: [8192]u8 = undefined;
    while (true) if ((file.readStreaming(io, &.{&scratch}) catch return) == 0) return;
}

extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
extern "kernel32" fn PeekNamedPipe(w.HANDLE, ?*anyopaque, u32, ?*u32, *u32, ?*u32) callconv(.winapi) w.BOOL;
