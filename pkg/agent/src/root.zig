//! One serialized executor per run. Share a Pool across sessions and a host store across restarts.
const std = @import("std");
const ai = @import("zigui_ai");
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;
const cp = @import("checkpoint.zig");
const model = @import("model.zig");
pub const Model = model.Options;
pub const Rounds = model.Rounds;
pub const Pool = @import("pool.zig").Pool;
pub const Store = cp.Store;
pub const Snapshot = cp.Snapshot;
pub const Job = cp.Job;
pub const JobFact = cp.JobFact;
pub const Lookup = cp.Lookup;
pub const Submission = cp.Submission;
pub const Event = cp.Event;

/// Host identities, never supplied by the model. Never reuse a run ID in the same scope.
pub const Scope = struct { user: u64, project: u64, session: u64, run: u64 };

/// Separate from provider call IDs, which may recur in another model step.
pub const Operation = struct { scope: Scope, step: u32, ordinal: u32 };

/// Returned by a side-effect-free host validator. Canonical arguments are the only input to commit.
pub const Plan = struct {
    resource: u64,
    version: u64,
    arguments: []const u8,
    /// Null is unpriced, not free. Explicitly set zero for free tools under a hard ceiling.
    max_cost_micros: ?u64 = null,
    permission: enum { allow, ask } = .ask,

    fn matches(self: Plan, other: Plan) bool {
        return self.resource == other.resource and self.version == other.version and
            self.max_cost_micros == other.max_cost_micros and self.permission == other.permission and
            eql(u8, self.arguments, other.arguments);
    }
};

/// Borrowed until Run.deinit. The host authenticates the respondent before passing the operation.
pub const Approval = struct {
    operation: Operation,
    call_id: []const u8,
    tool: []const u8,
    plan: Plan,
    expires_ns: i96,
    expires_unix_ns: i96,
};

/// Expected policy failures are paired tool results, not permission to try another tool.
pub const Check = union(enum) { invalid_arguments, outside_scope, denied, ready: Plan };

/// Text must be safe for the selected model. Use the supplied run allocator or stable storage.
pub const Result = struct {
    text: []const u8,
    is_error: bool = false,
    receipt: ?cp.Receipt = null,

    /// Serialize a host-approved value, never raw provider diagnostics or binary assets.
    pub fn structured(a: Allocator, value: anytype) !Result {
        return .{ .text = try std.json.Stringify.valueAlloc(a, value, .{}) };
    }
};

/// Borrowed immutable registration. Check the real resource, schema and permissions in prepare.
/// In execute atomically enforce scope/version and record the operation before side effects.
/// A thrown error ends this run without retry; return a Result for a known business failure.
pub const Tool = struct {
    spec: ai.Tool,
    context: *anyopaque,
    limit: u32 = std.math.maxInt(u32),
    prepare: *const fn (*anyopaque, Allocator, Scope, []const u8) anyerror!Check,
    execute: *const fn (*anyopaque, Allocator, Operation, Plan, *const ai.CancelToken) anyerror!Result,
};

/// Count model requests and attempted tool calls separately. Tool results are bounded in bytes.
pub const Limits = struct {
    steps: u32 = 8,
    calls: u32 = 16,
    result_bytes: usize = 64 * 1024,
    approval_ms: u32 = 60_000,
    context_bytes: usize = 1024 * 1024,
    cost_micros: ?u64 = null,
};

/// Pointers, target and tool descriptors must remain valid and immutable until deinit.
/// The host may cancel from another thread and set a total deadline before starting.
pub const Config = struct {
    client: ai.Client,
    target: ai.Target,
    scope: Scope,
    cancel: *const ai.CancelToken,
    tools: []const Tool,
    limits: Limits = .{},
    pool: ?*Pool = null,
    store: ?Store = null,
    lookup: ?Lookup = null,
    events: ?cp.Events = null,
    streaming: bool = false,
    model: Model = .{},
    rounds: ?Rounds = null,
    model_cost_micros: ?u64 = null,
    /// Change when grants, tool implementations, endpoint or other host policy changes.
    registry: u64 = 0,
};

/// No connection is held during approval. All returned slices borrow the run.
pub const Outcome = union(enum) {
    approval: Approval,
    completed: []const u8,
    limited: cp.Limit,
    waiting: Job,
    reconcile: Operation,
    failed: []const u8,
};

const Phase = enum { ready, running, paused, ended };

/// Single owner, single executor. Treat all fields as private; only the cancel token is concurrent.
pub const Run = struct {
    config: Config,
    arena: std.heap.ArenaAllocator,
    specs: []const ai.Tool,
    counts: []u32,
    history: std.ArrayList(ai.Message) = .empty,
    replies: std.ArrayList(ai.Response) = .empty,
    phase: Phase = .ready,
    steps: u32 = 0,
    calls: u32 = 0,
    batch: []const ai.Call = &.{},
    cursor: usize = 0,
    batch_start: ?usize = null,
    tool_limits: []const u32,
    jobs: std.ArrayList(Job) = .empty,
    receipts: std.ArrayList(Job) = .empty,
    charges: std.ArrayList(cp.Charge) = .empty,
    reserved: u64 = 0,
    revision: u64 = 0,
    fragment: u64 = 0,
    deadline_ns: ?i96 = null,
    state: cp.State = .ready,
    leased: bool = false,
    storage_failed: bool = false,

    /// Borrow the host and freeze its advertised tools. No inference or callbacks here.
    pub fn init(config: Config) !Run {
        if (config.tools.len > 128) return error.TooManyTools;
        var arena = std.heap.ArenaAllocator.init(config.client.allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const specs = try a.alloc(ai.Tool, config.tools.len);
        const limits = try a.alloc(u32, config.tools.len);
        for (config.tools, 0..) |tool, i| {
            for (specs[0..i]) |prior| {
                if (eql(u8, prior.name, tool.spec.name)) return error.DuplicateTool;
            }
            specs[i] = tool.spec;
            limits[i] = tool.limit;
        }
        const counts = try a.alloc(u32, specs.len);
        @memset(counts, 0);
        return .{
            .arena = arena,
            .config = config,
            .specs = specs,
            .counts = counts,
            .tool_limits = limits,
        };
    }

    /// Release all responses, plans and history after the last callback has returned.
    pub fn deinit(self: *Run) void {
        std.debug.assert(self.phase != .running);
        self.release();
        for (self.replies.items) |*reply| reply.deinit();
        self.arena.deinit();
        self.* = undefined;
    }

    /// Messages and their data are borrowed until deinit, including across approval waits.
    pub fn start(self: *Run, initial: []const ai.Message) !Outcome {
        if (self.phase != .ready) return error.AlreadyStarted;
        try self.acquire();
        errdefer self.release();
        try self.history.appendSlice(self.arena.allocator(), initial);
        if (self.config.cancel.deadline_ns) |d| self.deadline_ns = self.wall() +| (d -| self.now());
        self.phase = .running;
        return self.drive() catch |err| self.abort(err);
    }

    fn acquire(self: *Run) !void {
        if (self.config.pool) |pool| try pool.acquire(self.config.scope);
        self.leased = true;
    }

    fn release(self: *Run) void {
        if (!self.leased) return;
        if (self.config.pool) |pool| pool.release(self.config.scope);
        self.leased = false;
    }

    fn abort(self: *Run, err: anyerror) anyerror {
        defer self.release();
        self.phase = .ended;
        // A failed save, uncertain submission or interrupted POST keeps the last reliable intent.
        if (!self.storage_failed and self.state != .submitting and self.state != .model and
            (self.state != .waiting or err == error.Canceled or err == error.Timeout))
        {
            cp.save(self, .{ .failed = @errorName(err) }, .finished) catch |e| return e;
        }
        return err;
    }

    /// Restore a trusted checkpoint with fresh host handles. Call proceed to advance or query it.
    pub fn restore(config: Config, bytes: []const u8) !Run {
        if (config.store == null) return error.MissingStore;
        var run = try init(config);
        errdefer run.deinit();
        const saved = try Snapshot.decode(run.arena.allocator(), bytes);
        try run.acquire();
        try saved.install(&run);
        run.phase = .paused;
        return run;
    }

    /// Poll authoritative job/operation state. Never repeat a possibly submitted request.
    pub fn proceed(self: *Run) !Outcome {
        if (self.phase != .paused) return error.NotPaused;
        self.phase = .running;
        return self.continueRun() catch |err| self.abort(err);
    }

    fn continueRun(self: *Run) !Outcome {
        switch (self.state) {
            .completed, .failed, .limited => return self.terminal(),
            .model => |op| return self.pause(.{ .reconcile = op }),
            else => try self.check(),
        }
        switch (self.state) {
            .approval => |p| return self.pause(.{ .approval = p }),
            .submitting => |s| {
                const unresolved: Outcome = .{ .reconcile = s.operation };
                const lookup = self.config.lookup orelse return self.pause(unresolved);
                const result = try lookup.operation(lookup.context, self.arena.allocator(), s) orelse
                    return self.pause(unresolved);
                try self.record(result);
            },
            else => {},
        }
        return self.drive();
    }

    /// Notifications only trigger a fresh query; duplicates and stale versions do not advance.
    pub fn notify(self: *Run, job: Job) !Outcome {
        if (self.phase != .paused or self.state != .waiting) return error.StaleJob;
        for (self.jobs.items) |pending| {
            if (std.meta.eql(job, pending)) return self.proceed();
        }
        return error.StaleJob;
    }

    /// A wrong or repeated ticket never consumes another pending decision. A matching decision
    /// is consumed before callbacks. Denial, expiry or changed authorization yields a tool error.
    pub fn answer(self: *Run, operation: Operation, approve: bool) !Outcome {
        if (self.phase != .paused or self.state != .approval) return error.StaleApproval;
        const pending = self.state.approval;
        if (!std.meta.eql(operation, pending.operation)) return error.StaleApproval;
        self.phase = .running;
        return self.decide(pending, approve) catch |err| self.abort(err);
    }

    fn expired(self: *Run, p: Approval) bool {
        return self.now() >= p.expires_ns or self.wall() >= p.expires_unix_ns;
    }

    fn decide(self: *Run, pending: Approval, approve: bool) !Outcome {
        try self.check();
        const call = self.batch[self.cursor];
        const tool = self.config.tools[self.index(call.name).?];
        const result = if (!approve)
            failure("approval denied")
        else if (self.expired(pending))
            failure("approval expired")
        else blk: {
            const check_result = try self.prepare(tool, call);
            if (check_result != .ready or !pending.plan.matches(check_result.ready))
                break :blk failure("authorization changed");
            if (self.expired(pending)) break :blk failure("approval expired");
            break :blk try self.invoke(tool, pending.operation, pending.plan);
        };
        try self.record(result);
        return self.drive();
    }

    /// Complete and partial history, including a pending assistant batch. Borrow until next call.
    pub fn messages(self: *const Run) []const ai.Message {
        return self.history.items;
    }

    fn now(self: *const Run) i96 {
        return std.Io.Timestamp.now(self.config.client.io, .awake).nanoseconds;
    }

    fn wall(self: *const Run) i96 {
        return std.Io.Timestamp.now(self.config.client.io, .real).nanoseconds;
    }

    fn check(self: *const Run) !void {
        try self.config.cancel.check(self.config.client.io);
        if (self.deadline_ns) |d| if (self.wall() >= d) return error.Timeout;
    }

    fn index(self: *const Run, name: []const u8) ?usize {
        for (self.specs, 0..) |spec, i| if (eql(u8, spec.name, name)) return i;
        return null;
    }

    fn pause(self: *Run, outcome: Outcome) Outcome {
        self.phase = .paused;
        return outcome;
    }

    fn terminal(self: *Run) Outcome {
        self.phase = .ended;
        self.release();
        return switch (self.state) {
            .completed => .{ .completed = self.history.items[self.history.items.len - 1].assistant.text },
            .failed => |reason| .{ .failed = reason },
            .limited => |limit| .{ .limited = limit },
            else => unreachable,
        };
    }

    fn finish(self: *Run, state: cp.State) !Outcome {
        try cp.save(self, state, .finished);
        return self.terminal();
    }

    fn drive(self: *Run) !Outcome {
        const cfg = self.config;
        while (true) {
            try self.check();
            if (self.cursor == self.batch.len) {
                if (self.jobs.items.len != 0) {
                    if (self.state != .waiting) try cp.save(self, .waiting, .waiting);
                    if (try cp.poll(self)) |job| return self.pause(.{ .waiting = job });
                    try self.check();
                }
                if (self.steps >= cfg.limits.steps) return self.finish(.{ .limited = .steps });
                try self.request();
                const reply = &self.replies.items[self.replies.items.len - 1];
                if (reply.finish == .stop) return self.finish(.completed);
                // The SDK already validated the entire batch, including IDs and JSON objects.
                if (self.batch.len > cfg.limits.calls - self.calls)
                    return self.finish(.{ .limited = .calls });
                for (self.batch) |call| {
                    const i = self.index(call.name) orelse continue;
                    if (self.counts[i] >= cfg.tools[i].limit)
                        return self.finish(.{ .limited = .tool });
                    self.counts[i] += 1;
                }
                try cp.save(self, .ready, .checkpoint);
                try self.check();
            }
            self.calls += 1;
            const call = self.batch[self.cursor];
            const i = self.index(call.name) orelse {
                try self.record(failure("unknown tool"));
                continue;
            };
            const tool = cfg.tools[i];
            const op: Operation = .{ .scope = cfg.scope, .step = self.steps, .ordinal = self.calls };
            const result = switch (try self.prepare(tool, call)) {
                .denied => failure("permission denied"),
                .invalid_arguments => failure("invalid arguments"),
                .outside_scope => failure("outside resource scope"),
                .ready => |plan| blk: {
                    if (plan.permission == .ask) {
                        const ttl = @as(i96, cfg.limits.approval_ms) * std.time.ns_per_ms;
                        // Validators may reuse normalization storage when the decision arrives.
                        var frozen = plan;
                        frozen.arguments = try self.arena.allocator().dupe(u8, plan.arguments);
                        const approval: Approval = .{
                            .operation = op,
                            .tool = call.name,
                            .call_id = call.id,
                            .plan = frozen,
                            .expires_ns = self.now() + ttl,
                            .expires_unix_ns = self.wall() + ttl,
                        };
                        try cp.save(self, .{ .approval = approval }, .approval);
                        return self.pause(.{ .approval = approval });
                    }
                    break :blk try self.invoke(tool, op, plan);
                },
            };
            try self.record(result);
        }
    }

    fn onText(ptr: *anyopaque, bytes: []const u8) bool {
        const self: *Run = @ptrCast(@alignCast(ptr));
        self.check() catch return false;
        self.fragment += 1;
        cp.publish(self, .delta, bytes);
        return true;
    }

    fn request(self: *Run) !void {
        const a = self.arena.allocator();
        try self.replies.ensureUnusedCapacity(a, 1);
        const cfg = self.config;
        var scratch = std.heap.ArenaAllocator.init(cfg.client.allocator);
        defer scratch.deinit();
        var req = try model.request(self, scratch.allocator());
        self.steps += 1;
        const op: Operation = .{ .scope = cfg.scope, .step = self.steps, .ordinal = 0 };
        try cp.reserve(self, op, cfg.model_cost_micros);
        try cp.save(self, .{ .model = op }, .checkpoint);
        try self.check();
        if (cfg.rounds) |rounds| rounds.begin(rounds.ptr, op);
        try self.check();
        if (self.deadline_ns) |due| {
            const ms = @divFloor(due - self.wall(), std.time.ns_per_ms);
            if (ms <= 0) return error.Timeout;
            req.timeout_ms = @intCast(@min(ms, req.timeout_ms));
        }
        const reply = if (cfg.streaming)
            try cfg.client.stream(req, .{ .ptr = self, .on_text = onText })
        else
            try cfg.client.complete(req);
        self.replies.appendAssumeCapacity(reply);
        try self.check();
        if (cfg.rounds) |rounds| try rounds.accept(rounds.ptr, op, &reply);
        try self.check();
        try self.history.ensureUnusedCapacity(a, 1 + reply.calls.len);
        self.batch_start = self.history.items.len;
        self.history.appendAssumeCapacity(.{ .assistant = .{
            .text = reply.text,
            .calls = reply.calls,
        } });
        self.batch = reply.calls;
        self.cursor = 0;
    }

    fn prepare(self: *Run, tool: Tool, call: ai.Call) !Check {
        try self.check();
        const a = self.arena.allocator();
        const value = try tool.prepare(tool.context, a, self.config.scope, call.arguments);
        try self.check();
        return value;
    }

    fn invoke(self: *Run, tool: Tool, op: Operation, plan: Plan) !Result {
        try self.check();
        try cp.reserve(self, op, plan.max_cost_micros);
        const approved = if (self.state == .approval) self.state.approval else null;
        try cp.save(self, .{ .submitting = .{ .operation = op, .plan = plan } }, .checkpoint);
        try self.check();
        if (approved) |p| if (self.expired(p)) return failure("approval expired");
        return tool.execute(tool.context, self.arena.allocator(), op, plan, self.config.cancel);
    }

    fn record(self: *Run, result: Result) !void {
        if (result.text.len > self.config.limits.result_bytes) return error.ResultTooLarge;
        if (!std.unicode.utf8ValidateSlice(result.text)) return error.InvalidToolResult;
        if (result.receipt) |receipt| {
            if (result.is_error or self.state != .submitting) return error.InvalidReceipt;
            const s = self.state.submitting;
            const job: Job = .{
                .operation = s.operation,
                .version = s.plan.version,
                .id = receipt.id,
            };
            try self.receipts.append(self.arena.allocator(), job);
            if (receipt.required) try self.jobs.append(self.arena.allocator(), job);
        }
        self.history.appendAssumeCapacity(.{ .tool = .{
            .call_id = self.batch[self.cursor].id,
            .text = result.text,
            .is_error = result.is_error,
        } });
        self.cursor += 1;
        try cp.save(self, .ready, .tool);
    }
};

test {
    _ = @import("pool.zig");
    _ = @import("context.zig");
}

fn failure(reason: []const u8) Result {
    return .{ .text = reason, .is_error = true };
}
