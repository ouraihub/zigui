//! Isolated consumer with atomically replaced local checkpoints and a queryable job ledger.
const std = @import("std");
const t = std.testing;
const ai = @import("zigui_ai");
const agent = @import("zigui_agent");
const Allocator = std.mem.Allocator;
const input = [_]ai.Message{.{ .user = .{ .text = "Render approved shots only" } }};
const one =
    \\{"id":"a","function":{"name":"render","arguments":"{}"}}
;
const two =
    \\{"id":"b","function":{"name":"render","arguments":"{}"}}
;
const prefix = "{\"choices\":[{\"message\":{\"tool_calls\":[";
const suffix = "]},\"finish_reason\":\"tool_calls\"}]}";
const complete =
    \\{"choices":[{"message":{"content":"Rendered"},"finish_reason":"stop"}]}
;
const first = "data: {\"choices\":[{\"delta\":{\"content\":\"Ren\"}}]}\n\n";
const last = "data: {\"choices\":[{\"delta\":{\"content\":\"dered\"}," ++
    "\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n";

const Host = struct {
    dir: std.Io.Dir,
    cancel: ai.CancelToken = .{},
    tools: [1]agent.Tool = undefined,
    posts: usize = 0,
    committed: [2]u32 = .{ 0, 0 },
    queryable: bool = false,
    finished: bool = false,
    receipt_lost: bool = false,
    batch: bool = false,
    repeat_call: bool = false,
    ask: bool = false,
    streaming: bool = false,
    cut: bool = false,
    timeout: bool = false,
    price: ?u64 = 3,
    queries: usize = 0,
    terminal: usize = 0,
    fragments: usize = 0,
    revision: u64 = 0,
    fail_revision: ?u64 = null,
    scope: agent.Scope = .{ .user = 1, .project = 2, .session = 3, .run = 4 },
    sync: ?*std.Io.Event = null,
    peer: ?*std.Io.Event = null,
    bad_event: bool = false,

    fn config(h: *Host) agent.Config {
        h.tools = .{.{
            .spec = .{ .name = "render", .description = "Render", .parameters = "{}" },
            .context = h,
            .prepare = prepare,
            .execute = execute,
        }};
        return .{
            .client = .{ .allocator = t.allocator, .io = t.io, .transport = post },
            .target = .{
                .base_url = "http://127.0.0.1",
                .key = "fixture-only-token",
                .model = "synthetic",
                .tools = true,
                .streaming = true,
            },
            .scope = h.scope,
            .tools = &h.tools,
            .cancel = &h.cancel,
            .store = .{ .context = h, .save = save },
            .events = .{ .context = h, .notify = event },
            .lookup = .{ .context = h, .operation = operation, .job = job },
            .streaming = h.streaming,
            .model_cost_micros = 2,
        };
    }

    fn from(ptr: *anyopaque) *Host {
        return @ptrCast(@alignCast(ptr));
    }

    fn load(h: *Host) ![]u8 {
        return h.dir.readFileAlloc(t.io, "state", t.allocator, .limited(1024 * 1024));
    }

    fn reopen(h: *Host, cfg: agent.Config) !agent.Run {
        const bytes = try h.load();
        defer t.allocator.free(bytes);
        try t.expect(std.mem.find(u8, bytes, "fixture-only-token") == null);
        return agent.Run.restore(cfg, bytes);
    }

    fn save(ptr: *anyopaque, scope: agent.Scope, before: u64, bytes: []const u8) !void {
        const h = from(ptr);
        if (!std.meta.eql(scope, h.scope) or h.revision != before) return error.Conflict;
        if (h.fail_revision == before + 1) return error.StorageUnavailable;
        try h.dir.writeFile(t.io, .{ .sub_path = "pending", .data = bytes });
        try h.dir.rename("pending", h.dir, "state", t.io);
        h.revision += 1;
    }

    fn event(ptr: *anyopaque, e: agent.Event) void {
        const h = from(ptr);
        if (!std.meta.eql(e.scope, h.scope) or e.revision != h.revision) h.bad_event = true;
        if (e.kind == .finished) h.terminal += 1;
        // Disconnect after the first provisional fragment; state remains authoritative.
        if (e.kind == .delta and h.fragments == 0) {
            if (e.fragment != 1 or !std.mem.eql(u8, e.text, "Ren")) h.bad_event = true;
            h.fragments += 1;
        }
    }

    fn prepare(ptr: *anyopaque, _: Allocator, _: agent.Scope, _: []const u8) !agent.Check {
        const h = from(ptr);
        return .{ .ready = .{
            .resource = 5,
            .version = 11,
            .arguments = "shot",
            .max_cost_micros = h.price,
            .permission = if (h.ask) .ask else .allow,
        } };
    }

    fn receipt(op: agent.Operation) agent.Result {
        return .{ .text = "accepted", .receipt = .{ .id = 100 + op.ordinal } };
    }

    fn execute(
        ptr: *anyopaque,
        _: Allocator,
        op: agent.Operation,
        _: agent.Plan,
        _: *const ai.CancelToken,
    ) !agent.Result {
        const h = from(ptr);
        h.committed[op.ordinal - 1] += 1;
        if (h.receipt_lost) return error.ReceiptLost;
        return receipt(op);
    }

    fn operation(ptr: *anyopaque, _: Allocator, s: agent.Submission) !?agent.Result {
        const h = from(ptr);
        if (h.committed[s.operation.ordinal - 1] != 1) return error.UnknownOperation;
        return if (h.queryable) receipt(s.operation) else null;
    }

    fn job(ptr: *anyopaque, id: agent.Job) !?agent.JobFact {
        const h = from(ptr);
        h.queries += 1;
        try t.expectEqual(100 + id.operation.ordinal, id.id);
        try t.expectEqual(11, id.version);
        return if (h.finished) .{ .status = .ready, .artifact = id.id + 10 } else null;
    }

    fn post(_: Allocator, _: std.Io, req: ai.Post, sink: ai.BodySink) ai.Error!u16 {
        const h = @constCast(@as(*const Host, @fieldParentPtr("cancel", req.cancel)));
        h.posts += 1;
        if (h.timeout) return error.Timeout;
        if (h.sync) |signal| {
            signal.set(t.io);
            h.peer.?.waitUncancelable(t.io);
        }
        if (req.streaming) {
            if (!sink.on_chunk(sink.ptr, first)) return error.Canceled;
            if (h.cut) return error.TransportFailed;
            if (!sink.on_chunk(sink.ptr, last)) return error.Canceled;
        } else {
            const body = if (h.posts > 1 and !h.repeat_call) complete else if (h.batch)
                prefix ++ one ++ "," ++ two ++ suffix
            else
                prefix ++ one ++ suffix;
            if (!sink.on_chunk(sink.ptr, body)) return error.InvalidResponse;
        }
        return 200;
    }
};

fn expectFact(message: ai.Message, id: u64) !void {
    const parsed = try std.json.parseFromSlice(std.json.Value, t.allocator, message.user.text, .{});
    defer parsed.deinit();
    const fields = parsed.value.object;
    try t.expectEqual(id, @as(u64, @intCast(fields.get("job").?.integer)));
    try t.expectEqual(11, fields.get("version").?.integer);
    try t.expectEqualStrings("ready", fields.get("status").?.string);
    try t.expectEqual(id + 10, @as(u64, @intCast(fields.get("artifact").?.integer)));
}

test "mismatched stored approval and detached waiting receipt cannot resume" {
    for ([_]bool{ true, false }) |ask| {
        var dir = t.tmpDir(.{});
        defer dir.cleanup();
        var host = Host{ .dir = dir.dir, .ask = ask };
        const cfg = host.config();
        var run = try agent.Run.init(cfg);
        defer run.deinit();
        _ = try run.start(&input);
        var snapshot = agent.Snapshot.capture(&run);
        if (ask) snapshot.state.approval.call_id = "other" else snapshot.receipts = &.{};
        const bad = try std.json.Stringify.valueAlloc(t.allocator, snapshot, .{});
        defer t.allocator.free(bad);
        try t.expectError(error.InvalidCheckpoint, agent.Run.restore(cfg, bad));
        try t.expectEqual(1, host.posts);
        try t.expectEqual(@as(u32, @intFromBool(!ask)), host.committed[0]);
    }
}

test "restoring over a shared ceiling does not strand the first model reservation" {
    var dir = t.tmpDir(.{});
    defer dir.cleanup();
    var h: Host = .{ .dir = dir.dir };
    var cfg = h.config();
    {
        var run = try agent.Run.init(cfg);
        defer run.deinit();
        _ = (try run.start(&input)).waiting;
    }
    var pool = agent.Pool.init(t.allocator, t.io, 4);
    defer pool.deinit();
    cfg.pool = &pool;
    try t.expectError(error.BudgetExceeded, h.reopen(cfg));
    try t.expectEqual(0, pool.usage());
    try pool.acquire(cfg.scope);
    pool.release(cfg.scope);
    try t.expectEqual(1, h.posts);
}

test "recover unknown submission by operation then job, not by resending" {
    var dir = t.tmpDir(.{});
    defer dir.cleanup();
    var h: Host = .{ .dir = dir.dir, .receipt_lost = true };
    var pool = agent.Pool.init(t.allocator, t.io, 7);
    defer pool.deinit();
    var cfg = h.config();
    cfg.pool = &pool;
    {
        var run = try agent.Run.init(cfg);
        defer run.deinit();
        try t.expectError(error.ReceiptLost, run.start(&input));
    }
    var job: agent.Job = undefined;
    {
        var restored = try h.reopen(cfg);
        defer restored.deinit();
        try t.expect((try restored.proceed()) == .reconcile);
        h.queryable = true;
        job = (try restored.proceed()).waiting;
        try t.expectEqual(101, job.id);
        var wrong = job;
        wrong.version += 1;
        try t.expectError(error.StaleJob, restored.notify(wrong));
    }
    {
        var restored = try h.reopen(cfg);
        defer restored.deinit();
        try t.expectEqual(job, (try restored.proceed()).waiting);
        h.finished = true;
        try t.expectEqualStrings("Rendered", (try restored.notify(job)).completed);
        try t.expectError(error.StaleJob, restored.notify(job));
        try expectFact(restored.messages()[3], 101);
    }
    var terminal = try h.reopen(cfg);
    defer terminal.deinit();
    try t.expectEqualStrings("Rendered", (try terminal.proceed()).completed);
    try t.expectEqual(1, h.committed[0]);
    try t.expectEqual(2, h.posts);
    try t.expectEqual(7, pool.usage());
    try t.expectEqual(1, h.terminal);
}

test "checkpoint failures before dispatch, after commit and mid-batch never replay" {
    for ([_]u64{ 3, 4, 5, 8, 9 }) |failure| {
        var dir = t.tmpDir(.{});
        defer dir.cleanup();
        var h: Host = .{
            .dir = dir.dir,
            .batch = true,
            .finished = true,
            .queryable = true,
            .fail_revision = failure,
        };
        const cfg = h.config();
        {
            var run = try agent.Run.init(cfg);
            defer run.deinit();
            try t.expectError(error.StorageUnavailable, run.start(&input));
        }
        try t.expectEqual(@as(u32, if (failure == 3) 0 else 1), h.committed[0]);
        h.fail_revision = null;
        var run = try h.reopen(cfg);
        defer run.deinit();
        try t.expectEqualStrings("Rendered", (try run.proceed()).completed);
        try t.expectEqual([2]u32{ 1, 1 }, h.committed);
        try t.expectEqual(2, h.posts);
        try t.expectEqualStrings("a", run.messages()[2].tool.call_id);
        try t.expectEqualStrings("b", run.messages()[3].tool.call_id);
        try expectFact(run.messages()[4], 101);
        try expectFact(run.messages()[5], 102);
    }
}

test "restored approval claims revision before mutation and rejects stale writers" {
    var dir = t.tmpDir(.{});
    defer dir.cleanup();
    var pool = agent.Pool.init(t.allocator, t.io, null);
    defer pool.deinit();
    var h: Host = .{ .dir = dir.dir, .ask = true, .finished = true };
    var cfg = h.config();
    cfg.pool = &pool;
    var pending: agent.Approval = undefined;
    {
        var run = try agent.Run.init(cfg);
        defer run.deinit();
        pending = (try run.start(&input)).approval;
        var other = try agent.Run.init(cfg);
        defer other.deinit();
        try t.expectError(error.Busy, other.start(&input));
    }
    const old = try h.load();
    defer t.allocator.free(old);
    {
        var run = try h.reopen(cfg);
        defer run.deinit();
        const restored = (try run.proceed()).approval;
        try t.expectEqualStrings("shot", restored.plan.arguments);
        try t.expectEqual(pending.operation, restored.operation);
        _ = try run.answer(restored.operation, true);
    }
    var stale = try agent.Run.restore(cfg, old);
    defer stale.deinit();
    try t.expectError(error.Conflict, stale.answer(pending.operation, true));
    try t.expectEqual(1, h.committed[0]);
    try t.expectEqual(1, h.terminal);
}

test "a timed-out POST stays uncertain across restart and is never sent twice" {
    var dir = t.tmpDir(.{});
    defer dir.cleanup();
    var h = Host{ .dir = dir.dir, .timeout = true };
    const cfg = h.config();
    {
        var run = try agent.Run.init(cfg);
        defer run.deinit();
        try t.expectError(error.Timeout, run.start(&input));
    }
    h.cancel.cancel();
    var restored = try h.reopen(cfg);
    defer restored.deinit();
    try t.expect((try restored.proceed()) == .reconcile);
    try t.expectEqual(1, h.posts);
    try t.expectEqual(0, h.terminal);
}

test "interrupted stream never promotes drafts; reconnect recovers full terminal once" {
    for ([_]bool{ false, true }) |cut| {
        var dir = t.tmpDir(.{});
        defer dir.cleanup();
        var h: Host = .{ .dir = dir.dir, .streaming = true, .cut = cut };
        const cfg = h.config();
        {
            var run = try agent.Run.init(cfg);
            defer run.deinit();
            if (cut) {
                try t.expectError(error.TransportFailed, run.start(&input));
            } else {
                _ = try run.start(&input);
            }
        }
        var run = try h.reopen(cfg);
        defer run.deinit();
        const outcome = try run.proceed();
        if (cut) {
            try t.expect(outcome == .reconcile);
            try t.expectEqual(1, run.messages().len);
            try t.expectEqual(0, h.terminal);
        } else {
            try t.expectEqualStrings("Rendered", outcome.completed);
            try t.expectEqual(1, h.terminal);
        }
        try t.expect(!h.bad_event);
        try t.expectEqual(1, h.fragments);
        try t.expectEqual(1, h.posts);
    }
}

test "unknown and cumulative costs stop before tool or next model, even after restore" {
    for ([_]?u64{ null, 3 }) |price| {
        var dir = t.tmpDir(.{});
        defer dir.cleanup();
        var h: Host = .{ .dir = dir.dir, .price = price };
        var cfg = h.config();
        cfg.limits.cost_micros = 5;
        {
            var run = try agent.Run.init(cfg);
            defer run.deinit();
            if (price == null) {
                try t.expectError(error.UnknownPrice, run.start(&input));
                try t.expectEqual(0, h.committed[0]);
                continue;
            }
            try t.expect((try run.start(&input)) == .waiting);
        }
        h.finished = true;
        var run = try h.reopen(cfg);
        defer run.deinit();
        try t.expectError(error.BudgetExceeded, run.proceed());
        try t.expectEqual(1, h.posts);
        try t.expectEqual(1, h.committed[0]);
    }
}

test "a repair with the same provider call ID consumes a fresh reservation" {
    var dir = t.tmpDir(.{});
    defer dir.cleanup();
    var h: Host = .{ .dir = dir.dir, .repeat_call = true, .finished = true };
    var pool = agent.Pool.init(t.allocator, t.io, 7);
    defer pool.deinit();
    var cfg = h.config();
    cfg.pool = &pool;
    var run = try agent.Run.init(cfg);
    defer run.deinit();
    try t.expectError(error.BudgetExceeded, run.start(&input));
    try t.expectEqual(7, pool.usage());
    try t.expectEqual(2, h.posts);
    try t.expectEqual([2]u32{ 1, 0 }, h.committed);
    try t.expectEqual(1, h.terminal);
}

test "unknown model price and insufficient context fail before transport" {
    for ([_]bool{ false, true }) |unknown| {
        var dir = t.tmpDir(.{});
        defer dir.cleanup();
        var h: Host = .{ .dir = dir.dir };
        var cfg = h.config();
        cfg.limits.cost_micros = 10;
        if (unknown) cfg.model_cost_micros = null else cfg.limits.context_bytes = 2;
        var run = try agent.Run.init(cfg);
        defer run.deinit();
        try t.expectError(if (unknown) error.UnknownPrice else error.ContextTooLarge, run.start(&input));
        try t.expectEqual(0, h.posts);
        try t.expectEqual(1, h.terminal);
    }
}

test "an older job cannot wake the next run and a canceled wait issues no more requests" {
    var dir = t.tmpDir(.{});
    defer dir.cleanup();
    var h: Host = .{ .dir = dir.dir };
    var run = try agent.Run.init(h.config());
    defer run.deinit();
    const job = (try run.start(&input)).waiting;
    var old = job;
    old.operation.scope.run -= 1;
    try t.expectError(error.StaleJob, run.notify(old));
    h.cancel.cancel();
    try t.expectError(error.Canceled, run.notify(job));
    try t.expectError(error.StaleJob, run.notify(job));
    try t.expectEqual(1, h.posts);
    try t.expectEqual(1, h.terminal);
}

test "two overlapping model streams preserve session-specific events and histories" {
    const Worker = struct {
        fn run(h: *Host, pool: *agent.Pool, result: *anyerror!void) void {
            defer h.sync.?.set(t.io);
            result.* = exercise(h, pool);
        }
        fn exercise(h: *Host, pool: *agent.Pool) !void {
            var cfg = h.config();
            cfg.pool = pool;
            var run_state = try agent.Run.init(cfg);
            defer run_state.deinit();
            const question: []const u8 = if (h.scope.session == 3) "first" else "second";
            _ = try run_state.start(&.{.{ .user = .{ .text = question } }});
            try t.expectEqualStrings(question, run_state.messages()[0].user.text);
            try t.expect(!h.bad_event);
            try t.expectEqual(1, h.terminal);
        }
    };
    var left = t.tmpDir(.{});
    defer left.cleanup();
    var right = t.tmpDir(.{});
    defer right.cleanup();
    var a: std.Io.Event = .unset;
    var b: std.Io.Event = .unset;
    var pool = agent.Pool.init(t.allocator, t.io, 4);
    defer pool.deinit();
    var h1: Host = .{ .dir = left.dir, .streaming = true, .sync = &a, .peer = &b };
    var h2: Host = .{ .dir = right.dir, .streaming = true, .sync = &b, .peer = &a };
    h2.scope.session += 1;
    var out1: anyerror!void = undefined;
    var out2: anyerror!void = undefined;
    const thread = try std.Thread.spawn(.{}, Worker.run, .{ &h1, &pool, &out1 });
    Worker.run(&h2, &pool, &out2);
    thread.join();
    try out1;
    try out2;
    try t.expectEqual(4, pool.usage());
}
