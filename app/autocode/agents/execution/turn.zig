//! One user-started turn in a Windows process job. Workers own the pipes and deliver
//! events to the UI thread; the job is terminated on stop, timeout and window teardown.
const std = @import("std");
const base = @import("zigui_base");
const proc = @import("zigui_proc");
const events = @import("autocode_agent_events");
const launch = @import("../engines/launch.zig");
const wire = @import("../adapters/wire.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Map = std.process.Environ.Map;

pub const Turn = struct {
    gpa: Allocator,
    io: Io,
    waker: base.Waker,
    args: std.heap.ArenaAllocator,
    env: *const Map,
    cwd: []const u8,
    cwd_inode: ?Io.File.INode,
    prompt: []const u8,
    backend: events.Backend,
    source: ?@import("managed.zig").Selection = null,
    config: ?Io.Dir = null,
    model: ?events.ModelChoice = null,
    effort: ?events.Effort = null,
    omp_permission: events.OmpPermission,
    span: ?base.log.Span,
    thread: std.Thread = undefined,

    mutex: Io.Mutex = .init,
    changed: Io.Condition = .init,
    child: ?*proc.Child = null,
    stop_reason: ?events.Outcome = null,
    result: ?Result = null,
    catalog_state: events.Catalog = .idle,
    waiting: ?u64 = null,
    decision: ?events.Decision = null,
    expires_at: Io.Clock.Timestamp = undefined, // Under mutex; initialized when the child is published.
    timeout_reason: ?TimeoutReason = null,
    permission_id: u64 = 0,
    bytes: usize = 0,
    frames: usize = 0,
    queue: [capacity]events.Event = undefined,
    head: usize = 0,
    count: usize = 0,

    pub const capacity = 128;
    pub const max_prompt_bytes = 128 * 1024;
    const max_event_bytes = 4 * 1024 * 1024;
    const max_events = 65_536;
    const max_idle_ms = 5 * 60 * 1000;
    const max_approval_ms = 5 * 60 * 1000;
    const max_discovery_ms = 5_000;
    const TimeoutReason = enum { idle, approval, discovery };
    const Phase = enum { resolve, prepare, launch, rpc };
    const FailureReason = enum { selection, credential, missing_engine, access_denied, invalid_executable, invalid_directory, launch_failed, disconnected, rejected, engine_error, protocol, out_of_memory, other };
    pub const Result = struct {
        outcome: events.Outcome,
        failure: ?Failure = null,
    };

    const Failure = struct {
        code: base.Code,
        phase: Phase,
        reason: FailureReason,

        fn fromError(phase: Phase, err: anyerror) Failure {
            const reason: FailureReason = switch (err) {
                error.SelectionFailed => .selection,
                error.CredentialUnsealFailed, error.CredentialVaultUnavailable, error.InvalidSealedProviderKey, error.InvalidProviderKey => .credential,
                error.FileNotFound, error.RuntimeMissing => if (phase == .resolve or phase == .launch) .missing_engine else .other,
                error.AccessDenied => .access_denied,
                error.InvalidExecutable => .invalid_executable,
                error.InvalidRoot, error.InvalidWorkingDirectory => .invalid_directory,
                error.CreateProcessFailed, error.JobSetupFailed, error.PipeSetupFailed, error.AttributeSetupFailed => .launch_failed,
                error.UnexpectedEof, error.ReadFailed, error.WriteFailed => if (phase == .rpc) .disconnected else .other,
                error.PromptRejected => .rejected,
                error.Protocol => .protocol,
                error.OutOfMemory => .out_of_memory,
                else => .other,
            };
            return .{
                .code = switch (reason) {
                    .selection, .invalid_directory => .invalid_input,
                    .credential, .access_denied => .unauthorized,
                    .missing_engine, .invalid_executable, .launch_failed, .disconnected, .rejected, .protocol => .unavailable,
                    .out_of_memory => .out_of_memory,
                    else => .internal,
                },
                .phase = phase,
                .reason = reason,
            };
        }
    };
    pub const Batch = struct { len: usize, result: ?Result, trace: base.TraceId };

    /// `env` and `waker` must outlive deinit. cwd and prompt are copied before returning.
    pub fn start(gpa: Allocator, io: Io, waker: base.Waker, env: *const Map, backend: events.Backend, cwd: []const u8, prompt: []const u8) !*Turn {
        return startWithSource(gpa, io, waker, env, backend, cwd, null, prompt, null, null, null, null, .ask, null);
    }

    /// Moves `span` to the turn on success; the caller still owns it on error.
    pub fn startWithSource(gpa: Allocator, io: Io, waker: base.Waker, env: *const Map, backend: events.Backend, cwd: []const u8, cwd_inode: ?Io.File.INode, prompt: []const u8, source: ?@import("managed.zig").Selection, config: ?Io.Dir, model: ?events.ModelChoice, effort: ?events.Effort, omp_permission: events.OmpPermission, span: ?base.log.Span) !*Turn {
        if (prompt.len == 0 or prompt.len > max_prompt_bytes) return error.InvalidPrompt;
        return spawn(gpa, io, waker, env, backend, cwd, cwd_inode, prompt, source, config, model, effort, omp_permission, span);
    }

    /// Starts a read-only OMP catalog query. `env`, `waker`, and `config` must outlive deinit.
    pub fn discover(gpa: Allocator, io: Io, waker: base.Waker, env: *const Map, cwd: []const u8, config: ?Io.Dir) !*Turn {
        return spawn(gpa, io, waker, env, .omp, cwd, null, "", null, config, null, null, .ask, null);
    }

    /// Ready rows and their strings are immutable and valid until deinit.
    pub fn catalog(self: *Turn) events.Catalog {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.catalog_state;
    }

    fn spawn(gpa: Allocator, io: Io, waker: base.Waker, env: *const Map, backend: events.Backend, cwd: []const u8, cwd_inode: ?Io.File.INode, prompt: []const u8, source: ?@import("managed.zig").Selection, config: ?Io.Dir, model: ?events.ModelChoice, effort: ?events.Effort, omp_permission: events.OmpPermission, span: ?base.log.Span) !*Turn {
        const self = try gpa.create(Turn);
        errdefer gpa.destroy(self);
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const root = try a.dupe(u8, cwd);
        const message = try a.dupe(u8, prompt);
        self.* = .{ .gpa = gpa, .io = io, .waker = waker, .args = arena, .env = env, .cwd = root, .cwd_inode = cwd_inode, .prompt = message, .backend = backend, .omp_permission = omp_permission, .span = span };
        self.config = config;
        self.effort = effort;
        if (prompt.len == 0) self.catalog_state = .loading;
        if (source) |selection| self.source = try selection.clone(a);
        if (model) |choice| {
            self.model = .{
                .id = try a.dupe(u8, choice.id),
                .provider = if (choice.provider) |name| try a.dupe(u8, name) else null,
            };
        }
        self.args = arena;
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        return self;
    }

    pub fn stop(self: *Turn) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.stopLocked(.canceled);
    }

    pub fn deinit(self: *Turn) void {
        self.dispose(null);
    }

    /// Stop and join before emitting a terminal for a batch the UI will not deliver.
    pub fn dispose(self: *Turn, override: ?events.Outcome) void {
        const guard = self.trace().associatePanic();
        defer guard.restore();
        self.stop();
        self.thread.join();
        const outcome = self.result.?.outcome;
        self.finish(override orelse if (outcome == .completed) .canceled else outcome);
        while (self.count > 0) : (self.count -= 1) {
            release(self.gpa, self.queue[self.head]);
            self.head = (self.head + 1) % capacity;
        }
        self.args.deinit();
        self.gpa.destroy(self);
    }

    pub fn trace(self: *const Turn) base.TraceId {
        return if (self.span) |*span| span.trace else .none;
    }

    /// Call only after a terminal batch is delivered or the worker is joined.
    pub fn finish(self: *Turn, outcome: events.Outcome) void {
        const span = if (self.span) |*value| value else return;
        const result = self.result.?;
        if (outcome == .failed) if (result.failure) |failure| {
            span.finish("app.agent.turn.finished", .{ .failure = failure.code }, .{
                .backend = self.backend,
                .phase = failure.phase,
                .reason = failure.reason,
            });
            return;
        };
        if (outcome == .timed_out) {
            span.finish("app.agent.turn.finished", .{ .failure = .timeout }, .{
                .backend = self.backend,
                .phase = Phase.rpc,
                .reason = self.timeout_reason.?,
            });
            return;
        }
        span.finish("app.agent.turn.finished", switch (outcome) {
            .completed => .success,
            .failed => .{ .failure = .internal },
            .canceled => .{ .failure = .canceled },
            .timed_out => unreachable,
        }, .{ .backend = self.backend });
    }

    pub fn reductionFailed(self: *Turn) void {
        if (self.span) |*span| span.event(.warn, "app.agent.turn.delivery_failed", .{ .code = base.Code.internal });
    }

    pub fn reply(self: *Turn, id: u64, decision: events.Decision) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.stop_reason != null or self.waiting != id or self.decision != null) return false;
        const now = Io.Clock.Timestamp.now(self.io, .awake);
        if (self.expireLocked(now)) return false;
        self.decision = decision;
        self.setDeadlineLocked(now, max_idle_ms);
        return true;
    }

    /// Moves all currently queued events to the UI thread, including any preceding the terminal result.
    pub fn take(self: *Turn, out: *[capacity]events.Event) Batch {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const len = self.count;
        for (out[0..len], 0..) |*event, i| event.* = self.queue[(self.head + i) % capacity];
        self.head = (self.head + len) % capacity;
        self.count = 0;
        self.changed.broadcast(self.io);
        return .{ .len = len, .result = self.result, .trace = self.trace() };
    }

    pub fn release(gpa: Allocator, event: events.Event) void {
        switch (event) {
            .text_delta, .text_completed, .thought_delta, .native_id => |text| gpa.free(text),
            .tool_started => |item| {
                gpa.free(item.label);
                gpa.free(item.input);
            },
            .tool_finished => |item| gpa.free(item.output),
            .permission_requested => |item| gpa.free(item.summary),
            else => {},
        }
    }

    fn stopLocked(self: *Turn, reason: events.Outcome) void {
        if (self.stop_reason != null or self.result != null) return;
        self.stop_reason = reason;
        if (self.child) |child| child.terminate();
        self.changed.broadcast(self.io);
    }

    fn run(self: *Turn) void {
        const guard = self.trace().associatePanic();
        defer guard.restore();
        var phase: Phase = .resolve;
        var rows: ?[]const events.Model = null;
        var result: Result = if (self.execute(&rows, &phase)) |outcome|
            .{ .outcome = outcome, .failure = if (outcome == .failed) .{ .code = .unavailable, .phase = phase, .reason = .engine_error } else null }
        else |err| if (err == error.Stopped) .{ .outcome = .canceled } else .{ .outcome = .failed, .failure = .fromError(phase, err) };
        self.mutex.lockUncancelable(self.io);
        if (self.stop_reason) |reason| result = .{ .outcome = reason };
        if (self.prompt.len == 0) self.catalog_state = if (result.outcome == .completed and rows != null) .{ .ready = rows.? } else .failed;
        self.result = result;
        self.mutex.unlock(self.io);
        self.waker.wake();
    }

    fn execute(self: *Turn, rows: *?[]const events.Model, phase: *Phase) !events.Outcome {
        const a = self.args.allocator();
        const base_args = (try launch.resolve(a, self.io, self.env, self.config, self.backend)).argv;
        phase.* = .prepare;
        const omp = @import("../adapters/omp.zig");
        if (self.effort != null and self.backend != .omp) return error.SelectionFailed;
        var selection: ?events.ModelChoice = null;
        if (self.source) |source| {
            if (self.model) |model| {
                if (model.provider != null or !std.mem.eql(u8, model.id, source.model))
                    return error.SelectionFailed;
            }
            if (self.backend != .dsh) selection = .{
                .id = source.model,
                .provider = try std.fmt.allocPrint(a, "autocode-{d}", .{source.id}),
            };
        } else if (self.model) |model| {
            if (self.backend != .omp or model.id.len == 0 or
                (model.provider orelse return error.SelectionFailed).len == 0)
                return error.SelectionFailed;
            selection = model;
        }
        var projection = if (self.source) |source| try @import("managed.zig").Launch.init(a, self.io, self.env, self.backend, source) else null;
        defer if (projection) |*value| value.deinit(self.io);
        const extra: []const []const u8 = if (self.prompt.len == 0) &.{ "--no-ui", "--no-session" } else if (projection) |value| value.args else &.{};
        const approval = if (self.backend == .omp) launch.ompApprovalArgs(self.omp_permission) else &.{};
        const args = if (extra.len == 0 and approval.len == 0) base_args else try std.mem.concat(a, []const u8, &.{ base_args, approval, extra });
        phase.* = .launch;
        var child: proc.Child = undefined;
        {
            // Serialize the final launch with cancellation, not executable resolution.
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.stop_reason != null) return error.Stopped;
            const cwd_pin = if (self.cwd_inode) |inode| blk: {
                const dir = try Io.Dir.openDirAbsolute(self.io, self.cwd, .{ .follow_symlinks = false });
                errdefer dir.close(self.io);
                const stat = try dir.stat(self.io);
                var path: [Io.Dir.max_path_bytes]u8 = undefined;
                if (stat.kind != .directory or stat.inode != inode or
                    !std.mem.eql(u8, self.cwd, path[0..try dir.realPath(self.io, &path)])) return error.InvalidRoot;
                break :blk dir;
            } else null;
            defer if (cwd_pin) |dir| dir.close(self.io);
            child = try proc.Child.spawn(self.gpa, .{ .argv = args, .cwd = self.cwd, .env = if (projection != null) &projection.?.env else null });
            self.expires_at = after(Io.Clock.Timestamp.now(self.io, .awake), if (self.prompt.len == 0) max_discovery_ms else max_idle_ms);
            self.child = &child;
        }
        defer child.deinit();
        var stderr: ?std.Thread = null;
        var timer: ?std.Thread = null;
        defer {
            self.mutex.lockUncancelable(self.io);
            child.terminate();
            self.child = null;
            self.changed.broadcast(self.io);
            self.mutex.unlock(self.io);
            if (stderr) |thread| thread.join();
            if (timer) |thread| thread.join();
            _ = child.waitTimeout(500) catch null;
        }
        stderr = try std.Thread.spawn(.{}, drainStderr, .{ self.io, child.stderrFile() });
        timer = try std.Thread.spawn(.{}, watchdog, .{self});
        const buffer = try self.gpa.alloc(u8, wire.line_limit + 2);
        defer self.gpa.free(buffer);
        var output = child.stdoutFile().readerStreaming(self.io, buffer);
        var input_buffer: [4096]u8 = undefined;
        var input = child.stdinFile().?.writerStreaming(self.io, &input_buffer);
        var reader = try proc.JsonlReader.init(&output.interface, wire.line_limit);
        var tools: wire.Tools = .{};
        defer tools.deinit(self.gpa);
        const link: wire.Link = .{
            .gpa = self.gpa,
            .reader = &reader,
            .writer = &input.interface,
            .sink = .{ .ptr = self, .emit = emit, .permission = permission },
            .tools = &tools,
        };
        phase.* = .rpc;
        if (self.prompt.len == 0) {
            rows.* = try omp.discover(link, a);
            return .completed;
        }
        return switch (self.backend) {
            .pi => @import("../adapters/pi.zig").run(link, self.prompt, selection),
            .omp => omp.run(link, self.prompt, selection, self.source == null, self.effort),
            .dsh => @import("../adapters/dsh.zig").run(link, self.cwd, self.prompt),
        };
    }

    fn drainStderr(io: Io, file: Io.File) void {
        var buffer: [8192]u8 = undefined;
        while (true) _ = file.readStreaming(io, &.{&buffer}) catch return;
    }

    fn after(now: Io.Clock.Timestamp, ms: u32) Io.Clock.Timestamp {
        return now.addDuration(.{ .clock = .awake, .raw = .fromMilliseconds(ms) });
    }

    fn setDeadlineLocked(self: *Turn, now: Io.Clock.Timestamp, ms: u32) void {
        self.expires_at = after(now, ms);
        self.changed.broadcast(self.io);
    }

    fn expireLocked(self: *Turn, now: Io.Clock.Timestamp) bool {
        if (now.compare(.lt, self.expires_at)) return false;
        self.timeout_reason = if (self.prompt.len == 0) .discovery else if (self.waiting != null and self.decision == null) .approval else .idle;
        self.stopLocked(.timed_out);
        return true;
    }

    fn recordProgressLocked(self: *Turn, event: events.Event, now: Io.Clock.Timestamp) void {
        if (self.prompt.len == 0 or self.waiting != null) return;
        const advances = switch (event) {
            .text_delta, .text_completed, .thought_delta => |text| text.len != 0,
            .tool_started, .tool_finished, .progress => true,
            else => false,
        };
        if (advances) self.setDeadlineLocked(now, max_idle_ms);
    }

    fn watchdog(self: *Turn) void {
        const guard = self.trace().associatePanic();
        defer guard.restore();
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (self.child != null and self.stop_reason == null) {
            if (self.expireLocked(.now(self.io, .awake))) return;
            self.changed.waitTimeout(self.io, &self.mutex, .{ .deadline = self.expires_at }) catch |err| switch (err) {
                error.Timeout => {}, // Progress may have moved the deadline before we regained the lock.
                error.Canceled => return,
            };
        }
    }

    fn emit(ptr: *anyopaque, event: events.Event) !void {
        const self: *Turn = @ptrCast(@alignCast(ptr));
        const size = switch (event) {
            .text_delta, .text_completed, .thought_delta, .native_id => |text| text.len,
            .tool_started => |item| item.label.len + item.input.len,
            .tool_finished => |item| item.output.len,
            .permission_requested => |item| item.summary.len,
            else => 0,
        };
        if (size > max_event_bytes - self.bytes or self.frames == max_events) return error.LimitExceeded;
        self.bytes += size;
        self.frames += 1;
        self.mutex.lockUncancelable(self.io);
        errdefer self.mutex.unlock(self.io);
        while (self.count == capacity and self.stop_reason == null) self.changed.waitUncancelable(self.io, &self.mutex);
        if (self.stop_reason != null) return error.Stopped;
        const now = Io.Clock.Timestamp.now(self.io, .awake);
        if (self.expireLocked(now)) return error.Stopped;
        const owned: events.Event = switch (event) {
            .text_delta => |text| .{ .text_delta = try self.gpa.dupe(u8, text) },
            .text_completed => |text| .{ .text_completed = try self.gpa.dupe(u8, text) },
            .thought_delta => |text| .{ .thought_delta = try self.gpa.dupe(u8, text) },
            .native_id => |text| .{ .native_id = try self.gpa.dupe(u8, text) },
            .tool_started => |item| blk: {
                const label = try self.gpa.dupe(u8, item.label);
                errdefer self.gpa.free(label);
                break :blk .{ .tool_started = .{ .id = item.id, .label = label, .input = try self.gpa.dupe(u8, item.input) } };
            },
            .tool_finished => |item| .{ .tool_finished = .{ .id = item.id, .failed = item.failed, .output = try self.gpa.dupe(u8, item.output) } },
            .permission_requested => |item| .{ .permission_requested = .{ .id = item.id, .summary = try self.gpa.dupe(u8, item.summary) } },
            else => event,
        };
        self.queue[(self.head + self.count) % capacity] = owned;
        self.count += 1;
        self.recordProgressLocked(event, now);
        self.mutex.unlock(self.io);
        if (event == .progress and event.progress == .retrying) if (self.span) |*span| {
            const retry = event.progress.retrying;
            span.event(.warn, "app.agent.turn.retrying", .{
                .backend = self.backend,
                .attempt = retry.attempt,
                .max_attempts = retry.max_attempts,
                .delay_ms = retry.delay_ms,
                .reason = retry.reason,
            });
        };
        self.waker.wake();
    }

    fn permission(ptr: *anyopaque, summary: []const u8, millis: ?u32) !bool {
        const self: *Turn = @ptrCast(@alignCast(ptr));
        const id = blk: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            const now = Io.Clock.Timestamp.now(self.io, .awake);
            if (self.stop_reason != null or self.expireLocked(now)) return error.Stopped;
            self.permission_id += 1;
            self.waiting = self.permission_id;
            self.decision = null;
            self.setDeadlineLocked(now, @min(millis orelse max_approval_ms, max_approval_ms));
            break :blk self.permission_id;
        };
        try emit(ptr, .{ .permission_requested = .{ .id = id, .summary = summary } });
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        defer self.waiting = null;
        while (self.decision == null and self.stop_reason == null) self.changed.waitUncancelable(self.io, &self.mutex);
        if (self.stop_reason != null) return error.Stopped;
        return self.decision.? == .allow_once;
    }
};

test "only meaningful progress extends the turn past its original idle deadline" {
    const t = std.testing;
    var turn: Turn = undefined;
    turn.io = t.io;
    turn.changed = .init;
    turn.child = null;
    turn.stop_reason = null;
    turn.result = null;
    turn.prompt = "test prompt";
    turn.waiting = null;
    turn.timeout_reason = null;
    const start: Io.Clock.Timestamp = .{ .clock = .awake, .raw = .fromNanoseconds(0) };
    turn.expires_at = Turn.after(start, Turn.max_idle_ms);
    const progress = Turn.after(start, Turn.max_idle_ms - 1);
    turn.recordProgressLocked(.{ .thought_delta = "Checking the file" }, progress);
    try t.expect(!turn.expireLocked(Turn.after(start, Turn.max_idle_ms)));
    const idle = Turn.after(progress, Turn.max_idle_ms);
    turn.recordProgressLocked(.text_boundary, Turn.after(progress, Turn.max_idle_ms - 1));
    turn.recordProgressLocked(.{ .text_delta = "" }, Turn.after(progress, Turn.max_idle_ms - 1));
    try t.expect(turn.expireLocked(idle));
    try t.expectEqual(events.Outcome.timed_out, turn.stop_reason.?);
    try t.expectEqual(Turn.TimeoutReason.idle, turn.timeout_reason.?);
}
