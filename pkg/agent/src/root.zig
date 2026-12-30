//! One serialized in-memory run. Only the SDK decodes model calls; only the host owns resources.
const std = @import("std");
const ai = @import("zigui_ai");
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

/// Host identities, never supplied by the model. Never reuse a run ID in the same scope.
pub const Scope = struct { user: u64, project: u64, session: u64, run: u64 };

/// Separate from provider call IDs, which may recur in another model step.
pub const Operation = struct { scope: Scope, step: u32, ordinal: u32 };

/// Returned by a side-effect-free host validator. Canonical arguments are the only input to commit.
pub const Plan = struct {
    resource: u64,
    version: u64,
    arguments: []const u8,
    max_cost_micros: u64 = 0,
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
};

/// Expected policy failures are paired tool results, not permission to try another tool.
pub const Check = union(enum) { invalid_arguments, outside_scope, denied, ready: Plan };

/// Text must be safe for the selected model. Use the supplied run allocator or stable storage.
pub const Result = struct { text: []const u8, is_error: bool = false };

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
};

/// No connection is held during approval. All returned slices borrow the run.
pub const Outcome = union(enum) {
    approval: Approval,
    completed: []const u8,
    limited: enum { steps, calls, tool },
};

const Phase = union(enum) { ready, running, waiting: Approval, ended };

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

    /// Borrow the host and freeze its advertised tools. No inference or callbacks here.
    pub fn init(config: Config) !Run {
        if (config.tools.len > 128) return error.TooManyTools;
        var arena = std.heap.ArenaAllocator.init(config.client.allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const specs = try a.alloc(ai.Tool, config.tools.len);
        for (config.tools, 0..) |tool, i| {
            for (specs[0..i]) |prior| {
                if (eql(u8, prior.name, tool.spec.name)) return error.DuplicateTool;
            }
            specs[i] = tool.spec;
        }
        const counts = try a.alloc(u32, specs.len);
        @memset(counts, 0);
        return .{ .arena = arena, .config = config, .specs = specs, .counts = counts };
    }

    /// Release all responses, plans and history after the last callback has returned.
    pub fn deinit(self: *Run) void {
        std.debug.assert(self.phase != .running);
        for (self.replies.items) |*reply| reply.deinit();
        self.arena.deinit();
        self.* = undefined;
    }

    /// Messages and their data are borrowed until deinit, including across approval waits.
    pub fn start(self: *Run, initial: []const ai.Message) !Outcome {
        if (self.phase != .ready) return error.AlreadyStarted;
        self.phase = .running;
        errdefer self.phase = .ended;
        try self.history.appendSlice(self.arena.allocator(), initial);
        return self.advance();
    }

    /// A wrong or repeated ticket never consumes another pending decision. A matching decision
    /// is consumed before callbacks. Denial, expiry or changed authorization yields a tool error.
    pub fn answer(self: *Run, operation: Operation, approve: bool) !Outcome {
        const pending = switch (self.phase) {
            .waiting => |p| p,
            else => return error.StaleApproval,
        };
        if (!std.meta.eql(operation, pending.operation)) return error.StaleApproval;
        self.phase = .running;
        errdefer self.phase = .ended;
        try self.check();
        const call = self.batch[self.cursor];
        const tool = self.config.tools[self.index(call.name).?];
        const result = if (!approve)
            failure("approval denied")
        else if (self.now() >= pending.expires_ns)
            failure("approval expired")
        else blk: {
            const check_result = try self.prepare(tool, call);
            if (check_result != .ready or !pending.plan.matches(check_result.ready))
                break :blk failure("authorization changed");
            if (self.now() >= pending.expires_ns) break :blk failure("approval expired");
            break :blk try self.invoke(tool, operation, pending.plan);
        };
        try self.record(result);
        return self.advance();
    }

    /// Complete and partial history, including a pending assistant batch. Borrow until next call.
    pub fn messages(self: *const Run) []const ai.Message {
        return self.history.items;
    }

    fn now(self: *const Run) i96 {
        return std.Io.Timestamp.now(self.config.client.io, .awake).nanoseconds;
    }

    fn check(self: *const Run) !void {
        try self.config.cancel.check(self.config.client.io);
    }

    fn index(self: *const Run, name: []const u8) ?usize {
        for (self.specs, 0..) |spec, i| if (eql(u8, spec.name, name)) return i;
        return null;
    }

    fn finish(self: *Run, outcome: Outcome) Outcome {
        self.phase = .ended;
        return outcome;
    }

    fn advance(self: *Run) !Outcome {
        const cfg = self.config;
        while (true) {
            try self.check();
            if (self.cursor == self.batch.len) {
                if (self.steps >= cfg.limits.steps) return self.finish(.{ .limited = .steps });
                try self.request();
                const reply = &self.replies.items[self.replies.items.len - 1];
                if (reply.finish == .stop) return self.finish(.{ .completed = reply.text });
                // The SDK already validated the entire batch, including IDs and JSON objects.
                if (self.batch.len > cfg.limits.calls - self.calls)
                    return self.finish(.{ .limited = .calls });
                for (self.batch) |call| {
                    const i = self.index(call.name) orelse continue;
                    if (self.counts[i] >= cfg.tools[i].limit)
                        return self.finish(.{ .limited = .tool });
                    self.counts[i] += 1;
                }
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
                        };
                        self.phase = .{ .waiting = approval };
                        return .{ .approval = approval };
                    }
                    break :blk try self.invoke(tool, op, plan);
                },
            };
            try self.record(result);
        }
    }

    fn request(self: *Run) !void {
        const a = self.arena.allocator();
        try self.replies.ensureUnusedCapacity(a, 1);
        self.steps += 1;
        const reply = try self.config.client.complete(.{
            .target = self.config.target,
            .messages = self.history.items,
            .tools = self.specs,
            .cancel = self.config.cancel,
        });
        self.replies.appendAssumeCapacity(reply);
        try self.check();
        try self.history.ensureUnusedCapacity(a, 1 + reply.calls.len);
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
        return tool.execute(tool.context, self.arena.allocator(), op, plan, self.config.cancel);
    }

    fn record(self: *Run, result: Result) !void {
        if (result.text.len > self.config.limits.result_bytes) return error.ResultTooLarge;
        if (!std.unicode.utf8ValidateSlice(result.text)) return error.InvalidToolResult;
        self.history.appendAssumeCapacity(.{ .tool = .{
            .call_id = self.batch[self.cursor].id,
            .text = result.text,
            .is_error = result.is_error,
        } });
        self.cursor += 1;
    }
};

fn failure(reason: []const u8) Result {
    return .{ .text = reason, .is_error = true };
}
