//! Host-owned compare-and-swap persistence. No endpoints, credentials or executable callbacks.
const std = @import("std");
const api = @import("root.zig");
const ai = @import("zigui_ai");
const Allocator = std.mem.Allocator;

/// Receipt IDs belong to the host, not the model. An optional receipt never blocks inference.
pub const Receipt = struct { id: u64, required: bool = true };

/// Poll by this full identity. A changed version or stale notification cannot satisfy the wait.
pub const Job = struct {
    operation: api.Operation,
    version: u64,
    id: u64,
};

/// Only a closed status vocabulary and a project-local reference cross into history.
pub const JobFact = struct {
    status: enum { ready, failed, canceled, obsolete },
    artifact: ?u64 = null,
};

/// Query returns authoritative data, never an instruction to resubmit.
pub const Lookup = struct {
    context: *anyopaque,
    operation: *const fn (*anyopaque, Allocator, Submission) anyerror!?api.Result,
    job: *const fn (*anyopaque, Job) anyerror!?JobFact,
};

/// Captured before effect dispatch. Only the query callback may use a restored submission.
pub const Submission = struct { operation: api.Operation, plan: api.Plan };

/// The store must atomically replace only the expected revision for this scope (0 = absent).
/// Copy bytes before returning. An error stops the executor; reload from authoritative storage.
pub const Store = struct {
    context: *anyopaque,
    save: *const fn (*anyopaque, api.Scope, u64, []const u8) anyerror!void,
};

/// Revision identifies a committed state; fragment numbers order provisional text after it.
/// Subscribers reconnect from the latest checkpoint, never by replaying partial response data.
pub const Event = struct {
    scope: api.Scope,
    revision: u64,
    fragment: u64 = 0,
    kind: enum { checkpoint, delta, approval, tool, waiting, finished },
    text: []const u8 = "",
};

/// Borrow event data during the callback only. Never reenter the worker from notify.
pub const Events = struct {
    context: *anyopaque,
    notify: *const fn (*anyopaque, Event) void,
};

pub const Limit = enum { steps, calls, tool };
pub const State = union(enum) {
    ready,
    model: api.Operation,
    approval: api.Approval,
    submitting: Submission,
    waiting,
    completed,
    limited: Limit,
    failed: []const u8,
};

pub const Charge = struct { operation: api.Operation, micros: ?u64 };

/// Trusted, authenticated host data only. Persisted slices refer to values, not live handles.
/// Registry revision covers endpoint, tool implementations, grants and host policy.
pub const Snapshot = struct {
    format: u16,
    scope: api.Scope,
    registry: u64,
    revision: u64,
    state: State,
    messages: []const ai.Message,
    batch_start: ?usize,
    cursor: usize,
    counts: []const u32,
    calls: u32,
    steps: u32,
    jobs: []const Job,
    receipts: []const Job,
    charges: []const Charge,
    limits: api.Limits,
    deadline_ns: ?i96,
    model: []const u8,
    protocol: ai.Protocol,
    tools: []const ai.Tool,
    tool_limits: []const u32,
    model_cost: ?u64,

    /// Decode into a caller-owned arena; input storage may be released immediately.
    pub fn decode(a: Allocator, bytes: []const u8) !Snapshot {
        const s = try std.json.parseFromSliceLeaky(Snapshot, a, bytes, .{ .allocate = .alloc_always });
        if (s.format != 1 or s.revision == 0 or s.steps > s.limits.steps or
            s.calls > s.limits.calls or s.tools.len != s.counts.len or
            s.tools.len != s.tool_limits.len) return error.InvalidCheckpoint;
        if (s.batch_start) |i| {
            if (i >= s.messages.len or s.messages[i] != .assistant) return error.InvalidCheckpoint;
            const calls = s.messages[i].assistant.calls;
            if (s.cursor > calls.len or s.cursor > s.messages.len - i - 1)
                return error.InvalidCheckpoint;
            for (calls[0..s.cursor], 0..) |call, j| {
                const item = s.messages[i + j + 1];
                if (item != .tool or !std.mem.eql(u8, item.tool.call_id, call.id))
                    return error.InvalidCheckpoint;
            }
            if ((s.state == .approval or s.state == .submitting) and s.cursor >= calls.len)
                return error.InvalidCheckpoint;
        } else if (s.cursor != 0 or s.state == .approval or s.state == .submitting)
            return error.InvalidCheckpoint;
        if (s.state == .waiting and s.jobs.len == 0) return error.InvalidCheckpoint;
        for (s.jobs) |job| {
            if (!std.meta.eql(job.operation.scope, s.scope) or job.operation.step > s.steps or
                job.operation.ordinal == 0 or job.operation.ordinal > s.calls) return error.InvalidCheckpoint;
            for (s.receipts) |receipt| {
                if (std.meta.eql(receipt, job)) break;
            } else return error.InvalidCheckpoint;
        }
        const op: ?api.Operation = switch (s.state) {
            .model => |operation| operation,
            .approval => |approval| approval.operation,
            .submitting => |pending| pending.operation,
            else => null,
        };
        if (op) |operation| {
            if (!std.meta.eql(operation.scope, s.scope) or operation.step != s.steps or
                operation.ordinal != (if (s.state == .model) @as(u32, 0) else s.calls)) return error.InvalidCheckpoint;
        }
        if (s.state == .approval) {
            const call = s.messages[s.batch_start.?].assistant.calls[s.cursor];
            const p = s.state.approval;
            if (!std.mem.eql(u8, call.id, p.call_id) or !std.mem.eql(u8, call.name, p.tool)) return error.InvalidCheckpoint;
            for (s.tools) |tool| {
                if (std.mem.eql(u8, tool.name, p.tool)) break;
            } else return error.InvalidCheckpoint;
        }
        if (s.state == .completed and (s.messages.len == 0 or
            s.messages[s.messages.len - 1] != .assistant)) return error.InvalidCheckpoint;
        return s;
    }

    pub fn capture(r: *const api.Run) Snapshot {
        const cfg = r.config;
        return .{
            .format = 1,
            .scope = cfg.scope,
            .registry = cfg.registry,
            .revision = r.revision,
            .state = r.state,
            .messages = r.history.items,
            .batch_start = r.batch_start,
            .cursor = r.cursor,
            .counts = r.counts,
            .calls = r.calls,
            .steps = r.steps,
            .jobs = r.jobs.items,
            .receipts = r.receipts.items,
            .charges = r.charges.items,
            .limits = cfg.limits,
            .deadline_ns = r.deadline_ns,
            .model = cfg.target.model,
            .protocol = cfg.target.protocol,
            .tools = r.specs,
            .tool_limits = r.tool_limits,
            .model_cost = cfg.model_cost_micros,
        };
    }

    pub fn install(s: Snapshot, r: *api.Run) !void {
        const cfg = r.config;
        const eq = std.mem.eql;
        if (!std.meta.eql(cfg.scope, s.scope) or cfg.registry != s.registry or
            cfg.target.protocol != s.protocol or !eq(u8, cfg.target.model, s.model) or
            !std.meta.eql(cfg.limits, s.limits) or !eq(u32, r.tool_limits, s.tool_limits) or
            cfg.model_cost_micros != s.model_cost) return error.CheckpointMismatch;
        for (r.specs, s.tools) |live, old| {
            if (!eq(u8, live.name, old.name) or !eq(u8, live.parameters, old.parameters) or
                !eq(u8, live.description, old.description)) return error.CheckpointMismatch;
        }
        const a = r.arena.allocator();
        r.state = s.state;
        r.revision = s.revision;
        r.deadline_ns = s.deadline_ns;
        r.cursor = s.cursor;
        r.calls = s.calls;
        r.steps = s.steps;
        @memcpy(r.counts, s.counts);
        try r.history.appendSlice(a, s.messages);
        r.batch_start = s.batch_start;
        if (s.batch_start) |i| {
            r.batch = s.messages[i].assistant.calls;
            try r.history.ensureUnusedCapacity(a, r.batch.len - s.cursor);
        }
        try r.jobs.appendSlice(a, s.jobs);
        try r.receipts.appendSlice(a, s.receipts);
        // Validate and allocate locally before mutating a shared budget. Charges are
        // emitted in (step, ordinal) order, even when the provider reuses a call ID.
        var last: ?api.Operation = null;
        for (s.charges) |charge| {
            const op = charge.operation;
            if (!std.meta.eql(op.scope, s.scope) or op.step == 0 or op.step > s.steps or
                op.ordinal > s.calls) return error.InvalidCheckpoint;
            if (last) |prev| {
                if (op.step < prev.step or (op.step == prev.step and op.ordinal <= prev.ordinal))
                    return error.InvalidCheckpoint;
            }
            last = op;
            try checkCost(r, charge.micros);
            r.reserved += charge.micros orelse 0;
        }
        try r.charges.appendSlice(a, s.charges);
        if (cfg.pool) |pool| try pool.restoreCharges(s.charges);
    }
};

fn checkCost(r: *const api.Run, micros: ?u64) !void {
    const cap = r.config.limits.cost_micros;
    if (cap != null and micros == null) return error.UnknownPrice;
    if ((micros orelse 0) > (cap orelse std.math.maxInt(u64)) - r.reserved) return error.BudgetExceeded;
}

pub fn reserve(r: *api.Run, op: api.Operation, micros: ?u64) !void {
    try checkCost(r, micros);
    if (micros != 0) try r.charges.ensureUnusedCapacity(r.arena.allocator(), 1);
    if (r.config.pool) |pool| try pool.reserve(op, micros);
    r.reserved += micros orelse 0;
    if (micros != 0) r.charges.appendAssumeCapacity(.{
        .operation = op,
        .micros = micros,
    });
}

/// The waiting checkpoint precedes the first query, including already completed jobs.
pub fn poll(r: *api.Run) !?Job {
    const lookup = r.config.lookup orelse return r.jobs.items[0];
    const a = r.arena.allocator();
    while (r.jobs.items.len != 0) {
        try r.config.cancel.check(r.config.client.io);
        const job = r.jobs.items[0];
        const fact = try lookup.job(lookup.context, job) orelse return job;
        if (fact.status != .ready and fact.artifact != null) return error.InvalidJobFact;
        const data = try std.json.Stringify.valueAlloc(a, .{
            .job = job.id,
            .version = job.version,
            .step = job.operation.step,
            .ordinal = job.operation.ordinal,
            .status = fact.status,
            .artifact = fact.artifact,
        }, .{});
        if (data.len > r.config.limits.result_bytes) return error.ResultTooLarge;
        try r.history.append(a, .{ .user = .{ .text = data } });
        _ = r.jobs.orderedRemove(0);
        try save(r, if (r.jobs.items.len == 0) .ready else .waiting, .checkpoint);
    }
    return null;
}

pub fn publish(r: *api.Run, kind: @FieldType(Event, "kind"), text: []const u8) void {
    const events = r.config.events orelse return;
    events.notify(events.context, .{
        .scope = r.config.scope,
        .revision = r.revision,
        .fragment = r.fragment,
        .kind = kind,
        .text = text,
    });
}

pub fn save(r: *api.Run, state: State, kind: @FieldType(Event, "kind")) !void {
    r.state = state;
    r.fragment = 0;
    const before = r.revision;
    r.revision = try std.math.add(u64, before, 1);
    if (r.config.store) |store| {
        r.storage_failed = true;
        const a = r.config.client.allocator;
        const bytes = try std.json.Stringify.valueAlloc(a, Snapshot.capture(r), .{});
        defer a.free(bytes);
        try store.save(store.context, r.config.scope, before, bytes);
        r.storage_failed = false;
    }
    publish(r, kind, "");
}
