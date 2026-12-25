//! DAP session worker. Host owns consent and lifecycle; this module owns protocol state.
const std = @import("std");
const pipes = @import("pipes.zig");
const failureForSession = @import("../../../features/debugger/status.zig").failureForSession;
const proc = @import("zigui_proc");
const contract = @import("autocode_debugger_trace");
const launch = @import("../../../lsp/server/launch.zig");
const wire = @import("../../../features/debugger/protocol.zig");
const trace = @import("../../../features/debugger/log.zig");
const tcp = @import("tcp.zig");
const runtime = @import("runtime.zig");
const Io = std.Io;
const w = std.os.windows;
const operation_ms: u64 = 15_000;
const disconnect_ms: u64 = 600;
const detach_ms: u64 = 6_000; // Windows LLDB can wait up to five seconds to detach.
const preparation = @import("launch.zig");
const Preparation = preparation.Preparation;
const Plan = preparation.Plan;
const node = @import("node.zig");
const lifecycle = @import("lifecycle.zig");

const Transport = struct {
    reader: *Io.Reader,
    writer: *Io.Writer,
    poll: *const fn (?*anyopaque, Io) anyerror!bool,
    context: ?*anyopaque = null,
    attach_pipe: ?*pipes.AttachPipe = null,
    attach_job: ?w.HANDLE = null,
    adapter_may_be_attached: ?*bool = null,
    node_target: ?*const node.Target = null,

    fn next(self: Transport, frames: *proc.StdioReader) ![]const u8 {
        if (self.attach_pipe) |pipe| pipe.beginFrame();
        return try frames.next() orelse error.AdapterExited;
    }
};

pub const Session = struct {
    p: *const Preparation,
    plan: Plan,
    thread: std.Thread = undefined,
    mutex: Io.Mutex = .init,
    job: ?*proc.Child = null,
    paused_thread: ?u32 = null,
    pause_requested: bool = false,
    queued_resume: ?struct { thread: u32, action: wire.Resume } = null,
    log: trace.Trace = .{},
    progress: Progress = .{ .status = .starting },
    lifecycle: lifecycle.Controller = .{},

    pub const Progress = struct {
        status: contract.session.Status,
        done: bool = false,
        stopping: bool = false,
        deadline: u64 = 0,
        supports_granularity: bool = false,
        inspection: contract.inspection.Snapshot = .{},

        pub fn expired(self: *const Progress) bool {
            return self.deadline != 0 and GetTickCount64() >= self.deadline;
        }
    };

    pub fn snapshot(self: *Session) Progress {
        self.mutex.lockUncancelable(self.p.io);
        defer self.mutex.unlock(self.p.io);
        return self.progress;
    }

    pub fn resumeTarget(self: *Session, action: wire.Resume) void {
        self.mutex.lockUncancelable(self.p.io);
        defer self.mutex.unlock(self.p.io);
        if (self.lifecycleState() != .paused or self.queued_resume != null) return;
        const thread = self.paused_thread orelse return;
        self.queued_resume = .{ .thread = thread, .action = action };
        self.paused_thread = null;
    }

    pub fn pauseTarget(self: *Session) void {
        self.mutex.lockUncancelable(self.p.io);
        defer self.mutex.unlock(self.p.io);
        if (self.lifecycleState() == .running and !self.pause_requested)
            self.pause_requested = true;
    }

    pub fn disconnect(self: *Session) void {
        self.mutex.lockUncancelable(self.p.io);
        defer self.mutex.unlock(self.p.io);
        if (!self.transition(.disconnect)) return;
        self.progress.stopping = true;
        self.progress.deadline = GetTickCount64() + (if (self.p.attach != null) detach_ms else disconnect_ms);
    }

    pub fn join(self: *Session) void {
        self.mutex.lockUncancelable(self.p.io);
        if (self.p.attach == null) {
            _ = self.transition(.canceled);
            if (self.job) |child| child.terminate();
        } else if (self.transition(.disconnect)) {
            self.progress.stopping = true;
            self.progress.deadline = GetTickCount64() + detach_ms;
        }
        self.mutex.unlock(self.p.io);
        self.thread.join();
    }

    pub fn run(self: *Session) void {
        const status = self.drive() catch |err| failureForSession(err);
        self.mutex.lockUncancelable(self.p.io);
        const final_status = if (self.isStopping() and self.p.attach == null) .stopped else status;
        _ = self.transition(switch (final_status) {
            .stopped => .canceled,
            .ended => .ended,
            else => .failed,
        });
        self.progress.status = final_status;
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
        if (self.isStopping()) return error.Canceled;
        const argv = self.plan.argv;
        return proc.Child.spawn(p.gpa, .{
            .argv = argv,
            .env = &self.plan.env,
            .cwd = std.Io.Dir.path.dirname(self.plan.adapter.path) orelse return error.InvalidInput,
        });
    }

    fn drive(self: *Session) !contract.session.Status {
        const p = self.p;
        self.publish(.starting, null, if (p.tcp_timeout) |timeout| operation_ms + timeout else operation_ms);
        const root_pin = try p.pinRoot();
        defer root_pin.close(p.io);
        var cwd_pin = try p.pinCwd(root_pin, self.plan);
        defer if (cwd_pin) |*pin| pin.deinit(p.gpa);
        if (p.attach) |selected| try selected.recheck(p.gpa, p.io, p.root, p.inode);
        var target_pin: ?preparation.TargetPin = try p.pinTarget(self.plan, root_pin);
        defer if (target_pin) |*pin| pin.close(p);
        const runtime_pin = if (self.plan.runtime_exe) |host| try launch.verified(p.gpa, p.io, host.path, host.sha256) else null;
        defer if (runtime_pin) |pin| pin.close(p.io);
        var script_pin = try p.pinAdapterScript(self.plan);
        defer if (script_pin) |*pin| pin.deinit(p.gpa);
        var child = try self.spawn();
        defer child.deinit();
        const attaching = p.attach != null;
        var adapter_may_be_attached = false;
        self.mutex.lockUncancelable(p.io);
        self.job = &child;
        const canceled = self.lifecycleState() == .stopped;
        self.mutex.unlock(p.io);
        var stderr: ?std.Thread = null;
        var stdout: ?std.Thread = null;
        var finished: std.atomic.Value(bool) = .init(false);
        const drain_stop: ?*const std.atomic.Value(bool) = if (attaching) &finished else null;
        defer {
            self.mutex.lockUncancelable(p.io);
            if (!adapter_may_be_attached) child.terminate();
            self.job = null;
            self.mutex.unlock(p.io);
            if (attaching) {
                child.closeStdin();
                finished.store(true, .release);
            }
            if (stderr) |thread| thread.join();
            if (stdout) |thread| thread.join();
            _ = child.waitTimeout(disconnect_ms) catch null;
        }
        if (canceled) return .stopped;
        stderr = try std.Thread.spawn(.{}, runtime.drainPipe, .{ p.io, child.stderrFile(), drain_stop });
        var rx_buffer: [8192]u8 = undefined;
        var tx_buffer: [4096]u8 = undefined;
        if (self.plan.port) |port| {
            stdout = try std.Thread.spawn(.{}, runtime.drainPipe, .{ p.io, child.stdoutFile(), drain_stop });
            const network = try tcp.Runtime.init();
            defer network.deinit();
            const socket = try tcp.open(p.gpa, p.io, port, child.processId(), p.tcp_timeout.?, stopConnecting, self);
            var connection = tcp.Connection.init(socket, &rx_buffer, &tx_buffer, isCanceled, self);
            defer connection.deinit();
            self.publish(.starting, null, operation_ms);
            if (self.plan.adapter_profile == .node or self.plan.adapter_profile == .browser) {
                const target = node.boot(p, &self.plan, &connection, &self.log, stopConnecting, self, operation_ms) catch |err| {
                    if (err == error.Canceled) return .stopped;
                    return err;
                };
                const child_socket = try tcp.open(p.gpa, p.io, port, child.processId(), p.tcp_timeout.?, stopConnecting, self);
                var child_rx: [8192]u8 = undefined;
                var child_tx: [4096]u8 = undefined;
                var session = tcp.Connection.init(child_socket, &child_rx, &child_tx, isCanceled, self);
                defer session.deinit();
                self.publish(.starting, null, operation_ms);
                return self.driveProtocol(.{
                    .reader = &session.reader,
                    .writer = &session.writer,
                    .poll = runtime.pollTcp,
                    .context = &session,
                    .node_target = &target,
                }, &target_pin);
            }
            return self.driveProtocol(.{ .reader = &connection.reader, .writer = &connection.writer, .poll = runtime.pollTcp, .context = &connection, .attach_job = if (attaching) child.job else null, .adapter_may_be_attached = if (attaching) &adapter_may_be_attached else null }, &target_pin);
        }
        if (attaching) {
            var pipe = try pipes.AttachPipe.init(p.io, child.stdoutFile(), child.stdinFile().?, &rx_buffer, &tx_buffer);
            return self.driveProtocol(.{ .reader = &pipe.reader, .writer = &pipe.writer, .poll = runtime.pollChild, .context = &child, .attach_pipe = &pipe, .attach_job = child.job, .adapter_may_be_attached = &adapter_may_be_attached }, &target_pin);
        }
        var tx = child.stdinFile().?.writerStreaming(p.io, &tx_buffer);
        var rx = child.stdoutFile().readerStreaming(p.io, &rx_buffer);
        return self.driveProtocol(.{ .reader = &rx.interface, .writer = &tx.interface, .poll = runtime.pollChild, .context = &child }, &target_pin);
    }

    fn lifecycleState(self: *const Session) lifecycle.State {
        return self.lifecycle.state();
    }

    fn transition(self: *Session, event: lifecycle.Event) bool {
        return self.lifecycle.transition(event);
    }

    fn isCanceled(ctx: *anyopaque) bool {
        const self: *Session = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.p.io);
        defer self.mutex.unlock(self.p.io);
        return self.lifecycleState() == .stopped;
    }

    fn stopConnecting(ctx: *anyopaque) bool {
        const self: *Session = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.p.io);
        defer self.mutex.unlock(self.p.io);
        return self.isStopping();
    }

    fn isStopping(self: *const Session) bool {
        return self.lifecycleState() == .stopping or self.lifecycleState() == .stopped;
    }

    fn driveProtocol(self: *Session, transport: Transport, target_pin: *?preparation.TargetPin) !contract.session.Status {
        const p = self.p;
        const scratch = try p.gpa.alloc(u8, wire.max_body);
        defer p.gpa.free(scratch);
        var frames = proc.StdioReader.init(transport.reader, scratch);
        try wire.initialize(p.gpa, transport.writer, p.io, &self.log, self.plan.adapter_profile.id(), false);
        const selected_process = p.attach;
        var startup: wire.Startup = .{
            .mode = if (selected_process != null) .attach else .launch,
            .has_breakpoint = p.line != 0,
            .allow_pending_breakpoint = self.plan.adapter_profile == .dotnet or transport.node_target != null,
        };
        var next: u32 = wire.first_resume;
        var pending: ?wire.PendingResume = null;
        var pause: ?wire.PendingPause = null;
        var threads: ?wire.PendingThreads = null;
        var awaiting_stop = false;
        var stop_sent = false;
        var attach_sent = false;
        // Errors (including an unverified breakpoint) still require detach.
        defer if (attach_sent) self.detach(transport, next, &frames) catch {};
        var paused: ?struct { thread: u32, breakpoint: bool } = null;
        var inspect: @import("../../../features/debugger/inspect.zig").Inspect = .{};
        var output_dirty = false;
        var output_wake: u64 = 0;
        while (true) {
            self.mutex.lockUncancelable(p.io);
            const stop = self.lifecycleState() == .stopping;
            const deadline = self.progress.deadline;
            const cancel = self.lifecycleState() == .stopped;
            const queued = self.queued_resume;
            self.queued_resume = null;
            const pause_requested = self.pause_requested;
            self.pause_requested = false;
            self.mutex.unlock(p.io);
            if (cancel) return .stopped;
            if (stop and !stop_sent) {
                if (selected_process != null) {
                    if (!attach_sent) return .stopped;
                    attach_sent = false;
                    try self.detach(transport, next, &frames);
                    return .stopped;
                }
                try wire.disconnect(p.gpa, transport.writer, next, .launch, p.io, &self.log);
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
            if (!stop and pause_requested and paused == null and pause == null and pending == null and threads == null and !awaiting_stop and startup.configuration_ok and startup.target_ok) {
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
            if (selected_process != null and deadline != 0 and GetTickCount64() >= deadline) return .timed_out;
            if (transport.reader.bufferedLen() == 0 and !(try transport.poll(transport.context, p.io))) {
                try p.io.sleep(.fromMilliseconds(25), .awake);
                continue;
            }
            const payload = try transport.next(&frames);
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
                    (startup.target_ok and startup.configuration_ok and std.mem.eql(u8, category, "console")))
                {
                    inspect.snapshot.output(wire.text(wire.field(body, "output")));
                    output_dirty = true;
                }
            }
            // js-debug first initializes its collector, then initializes the bound target.
            if (transport.node_target != null and message == .initialized and
                startup.target_ok and startup.configuration_ok) continue;
            const step = try startup.accept(message);
            if (step == .launch or step == .attach) self.setCapabilities(startup.supports_stepping_granularity);
            switch (step) {
                .launch => {
                    const confirmed = try p.pinRoot();
                    defer confirmed.close(p.io);
                    self.mutex.lockUncancelable(p.io);
                    const canceled_launch = self.isStopping();
                    self.mutex.unlock(p.io);
                    if (canceled_launch) continue;
                    if (transport.node_target) |target| try target.start(.launch, p, transport.writer, &self.log) else try preparation.sendLaunch(&self.plan, p.gpa, transport.writer, p.io, &self.log);
                },
                .attach => {
                    try selected_process.?.recheck(p.gpa, p.io, p.root, p.inode);
                    if (stopConnecting(self)) continue;
                    if (transport.node_target) |target| {
                        attach_sent = true;
                        try target.start(.attach, p, transport.writer, &self.log);
                        continue;
                    }
                    // Windows may kill the debuggee when its debugger dies.
                    // Disable forced job cleanup before the adapter can attach.
                    if (!SetInformationJobObject(transport.attach_job.?, 9, &zero_job_limits, @sizeOf(JobLimits)).toBool())
                        return error.AttachUnsupported;
                    transport.adapter_may_be_attached.?.* = true;
                    attach_sent = true;
                    try preparation.sendAttach(&self.plan, selected_process.?.entry.pid, p.gpa, transport.writer, p.io, &self.log);
                },
                .breakpoint => try wire.send(p.gpa, transport.writer, 3, "setBreakpoints", .{ .source = .{ .path = self.plan.source }, .breakpoints = .{.{ .line = p.line }} }, p.io, &self.log),
                .configure => {
                    // CodeLLDB may defer the actual PID attach until this request.
                    if (selected_process) |selected| {
                        try selected.recheck(p.gpa, p.io, p.root, p.inode);
                        if (stopConnecting(self)) continue;
                    }
                    try wire.send(p.gpa, transport.writer, 4, "configurationDone", struct {}{}, p.io, &self.log);
                },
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
            if (startup.target_ok and startup.configuration_ok) {
                if (target_pin.*) |*pin| pin.close(p);
                target_pin.* = null;
            }
            if (message == .ended) {
                if (output_dirty) self.updateInspection(&inspect.snapshot, false);
                // A DAP termination event ends the session, not necessarily the OS process.
                // Let the adapter exit normally rather than forcing job teardown.
                attach_sent = false;
                return if (startup.target_ok) .ended else startup.targetFailure();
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
            if (startup.configuration_ok and startup.target_ok and pending == null and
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

    fn detach(self: *Session, transport: Transport, seq: u32, frames: *proc.StdioReader) !void {
        const p = self.p;
        wire.disconnect(p.gpa, transport.writer, seq, .attach, p.io, &self.log) catch return error.AttachDetachFailed;
        const deadline = GetTickCount64() + detach_ms;
        while (GetTickCount64() < deadline) {
            if (transport.reader.bufferedLen() == 0 and !(transport.poll(transport.context, p.io) catch return error.AttachDetachFailed)) {
                try p.io.sleep(.fromMilliseconds(25), .awake);
                continue;
            }
            const payload = transport.next(frames) catch return error.AttachDetachFailed;
            const parsed = try std.json.parseFromSlice(std.json.Value, p.gpa, payload, .{ .max_value_len = wire.max_body });
            defer parsed.deinit();
            self.log.received(p.io, parsed.value, payload.len);
            const message = wire.decode(parsed.value) catch continue;
            if (message == .response and message.response.id == seq and std.mem.eql(u8, message.response.command, "disconnect")) {
                if (!message.response.ok) return error.AttachDetachFailed;
                return;
            }
        }
        return error.AttachDetachFailed;
    }

    fn updateInspection(self: *Session, snapshot_value: *const contract.inspection.Snapshot, wake: bool) void {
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

    fn publish(self: *Session, status: contract.session.Status, thread: ?u32, timeout_ms: u64) void {
        self.mutex.lockUncancelable(self.p.io);
        if (!self.isStopping()) {
            const event: ?lifecycle.Event = switch (status) {
                .running => switch (self.lifecycleState()) {
                    .starting => .started,
                    .paused => .resumed,
                    else => null,
                },
                .paused, .breakpoint => if (self.lifecycleState() != .paused) .paused else null,
                else => null,
            };
            if (event) |next| if (!self.transition(next)) {
                self.mutex.unlock(self.p.io);
                return;
            };
            self.paused_thread = thread;
            self.progress.status = status;
            self.progress.deadline = if (timeout_ms != 0) GetTickCount64() + timeout_ms else 0;
        }
        self.mutex.unlock(self.p.io);
        self.p.waker.wake();
    }
};

const JobLimits = extern struct {
    basic: extern struct { per_process: i64, per_job: i64, flags: u32, min_ws: usize, max_ws: usize, active: u32, affinity: usize, priority: u32, scheduling: u32 },
    io_counters: [6]u64,
    memory_limits: [4]usize,
};
const zero_job_limits = std.mem.zeroes(JobLimits);

extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
extern "kernel32" fn SetInformationJobObject(w.HANDLE, u32, *const JobLimits, u32) callconv(.winapi) w.BOOL;
