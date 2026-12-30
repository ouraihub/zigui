//! Offline consumer. The SDK still encodes and decodes real Chat envelopes; no network or key.
const std = @import("std");
const ai = @import("zigui_ai");
const agent = @import("zigui_agent");

test {
    _ = @import("recovery.zig");
}
const t = std.testing;
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;
const scope: agent.Scope = .{ .user = 1, .project = 7, .session = 3, .run = 41 };
const prompt = [_]ai.Message{.{ .user = .{ .text = "Read the shot, then publish its title" } }};
const read_call =
    \\{"id":"a","function":{"name":"read_shot","arguments":"{\"shot\":7}"}}
;
const write_call =
    \\{"id":"b","function":{"name":"publish","arguments":"{\"shot\":7}"}}
;
const next_call =
    \\{"id":"c","function":{"name":"publish","arguments":"{\"shot\":7}"}}
;
const bad_batch = read_call ++ "," ++
    \\{"id":"b","function":{"name":"publish","arguments":"[]"}}
;
const policy_batch =
    \\{"id":"x","function":{"name":"publish_all","arguments":"{}"}},
    \\{"id":"y","function":{"name":"publish","arguments":"{\"shot\":8}"}},
    \\{"id":"z","function":{"name":"publish","arguments":"{\"shot\":true}"}}
;
const schema =
    \\{"type":"object","properties":{"shot":{"type":"integer"}},"required":["shot"]}
;

fn envelope(comptime batch: []const u8) []const u8 {
    return "{\"choices\":[{\"message\":{\"tool_calls\":[" ++ batch ++
        "]},\"finish_reason\":\"tool_calls\"}]}";
}

const Host = struct {
    cancel: ai.CancelToken = .{},
    tools: [2]agent.Tool = undefined,
    first: []const u8 = envelope(write_call),
    posts: u32 = 0,
    reads: u32 = 0,
    writes: u32 = 0,
    version: u64 = 1,
    permitted: bool = true,
    cost: u64 = 2,
    title: [4]u8 = "Dawn".*,
    published: [4]u8 = "----".*,
    stop_on_read: bool = false,
    read_limit: u32 = 2,
    fail_commit: bool = false,
    status: ?u16 = null,
    rounds: u32 = 0,
    reject: bool = false,

    fn begin(ptr: *anyopaque, op: agent.Operation) void {
        const self: *Host = @ptrCast(@alignCast(ptr));
        self.rounds = op.step;
    }

    fn accept(ptr: *anyopaque, op: agent.Operation, reply: *const ai.Response) !void {
        const self: *Host = @ptrCast(@alignCast(ptr));
        try t.expectEqual(self.rounds, op.step);
        try t.expectEqual(@as(?u16, 200), self.status);
        if (self.reject and reply.calls.len != 0) return error.Refused;
    }

    fn initRun(self: *Host, limits: agent.Limits) !agent.Run {
        self.tools = .{
            .{
                .spec = .{ .name = "read_shot", .description = "Read title", .parameters = schema },
                .context = self,
                .limit = self.read_limit,
                .prepare = inspect,
                .execute = read,
            },
            .{
                .spec = .{ .name = "publish", .description = "Publish title", .parameters = schema },
                .context = self,
                .prepare = propose,
                .execute = publish,
            },
        };
        return agent.Run.init(.{
            .scope = scope,
            .client = .{ .allocator = t.allocator, .io = t.io, .transport = post },
            .target = .{
                .base_url = "http://127.0.0.1",
                .model = "offline",
                .key = null,
                .tools = true,
                .reasoning = true,
            },
            .cancel = &self.cancel,
            .tools = &self.tools,
            .limits = limits,
            .rounds = .{ .ptr = self, .begin = begin, .accept = accept },
            .model = .{ .effort = .high, .max_output = 512, .http_status = &self.status },
        });
    }

    fn inspect(ptr: *anyopaque, a: Allocator, id: agent.Scope, raw: []const u8) !agent.Check {
        const self: *Host = @ptrCast(@alignCast(ptr));
        const input = std.json.parseFromSlice(struct { shot: u64 }, a, raw, .{}) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return .invalid_arguments;
        };
        defer input.deinit();
        if (input.value.shot != id.project) return .outside_scope;
        if (!self.permitted) return .denied;
        return .{ .ready = .{
            .permission = .allow,
            .resource = input.value.shot,
            .version = self.version,
            .arguments = &self.title,
        } };
    }

    fn propose(ptr: *anyopaque, a: Allocator, id: agent.Scope, raw: []const u8) !agent.Check {
        const self: *Host = @ptrCast(@alignCast(ptr));
        var value = try inspect(ptr, a, id, raw);
        if (value == .ready) {
            value.ready.permission = .ask;
            value.ready.max_cost_micros = self.cost;
        }
        return value;
    }

    fn read(
        ptr: *anyopaque,
        a: Allocator,
        _: agent.Operation,
        plan: agent.Plan,
        _: *const ai.CancelToken,
    ) !agent.Result {
        const self: *Host = @ptrCast(@alignCast(ptr));
        self.reads += 1;
        if (self.stop_on_read) self.cancel.cancel();
        return .{ .text = try a.dupe(u8, plan.arguments) };
    }

    fn publish(
        ptr: *anyopaque,
        _: Allocator,
        op: agent.Operation,
        plan: agent.Plan,
        _: *const ai.CancelToken,
    ) !agent.Result {
        const self: *Host = @ptrCast(@alignCast(ptr));
        try t.expectEqual(scope, op.scope);
        try t.expectEqual(scope.project, plan.resource);
        try t.expectEqual(self.version, plan.version);
        self.writes += 1;
        @memcpy(&self.published, plan.arguments);
        self.version += 1;
        if (self.fail_commit) return error.ReceiptLost;
        return .{ .text = "published" };
    }

    fn post(a: Allocator, _: std.Io, req: ai.Post, sink: ai.BodySink) ai.Error!u16 {
        const self: *Host = @constCast(@as(*const Host, @fieldParentPtr("cancel", req.cancel)));
        self.posts += 1;
        const body = try self.respond(a, req.body);
        if (!sink.on_chunk(sink.ptr, body)) return error.InvalidResponse;
        return 200;
    }

    fn respond(self: *Host, a: Allocator, body: []const u8) ai.Error![]const u8 {
        const doc = std.json.parseFromSlice(std.json.Value, a, body, .{}) catch
            return error.InvalidInput;
        defer doc.deinit();
        const request = doc.value.object;
        if (request.get("max_tokens").?.integer != 512 or
            !eql(u8, request.get("reasoning_effort").?.string, "high")) return error.InvalidInput;
        const tools = request.get("tools").?.array.items;
        const exhausted = self.read_limit == 0 or self.reads >= self.read_limit;
        if (tools.len != @as(usize, if (exhausted) 1 else 2)) return error.InvalidInput;
        const messages = request.get("messages").?.array.items;
        if (self.posts == 1) return self.first;
        const last = messages[messages.len - 1].object;
        if (!eql(u8, last.get("role").?.string, "tool")) return error.InvalidInput;
        const result = last.get("content").?.string;
        if (eql(u8, result, "Dawn")) {
            if (!eql(u8, last.get("tool_call_id").?.string, "a")) return error.InvalidInput;
            return envelope(write_call);
        }
        if (eql(u8, result, "published")) {
            if (self.writes == 0 or !eql(u8, &self.published, "Dawn") or
                !eql(u8, last.get("tool_call_id").?.string, "b")) return error.InvalidInput;
            return
            \\{"choices":[{"message":{"content":"Published Dawn"},"finish_reason":"stop"}]}
            ;
        }
        return
        \\{"choices":[{"message":{"content":"Not published"},"finish_reason":"stop"}]}
        ;
    }
};

test "model reads a real title, requests approval, then sees the committed result" {
    var host: Host = .{ .first = envelope(read_call), .read_limit = 1 };
    var run = try host.initRun(.{});
    defer run.deinit();
    const pending = (try run.start(&prompt)).approval;
    try t.expectEqualStrings("Dawn", pending.plan.arguments);
    try t.expectEqualStrings("b", pending.call_id);
    try t.expectEqual(1, host.reads);
    try t.expectEqual(0, host.writes);
    try t.expectEqual(2, host.posts);
    var foreign = pending.operation;
    foreign.scope.run += 1;
    try t.expectError(error.StaleApproval, run.answer(foreign, true));
    const done = try run.answer(pending.operation, true);
    try t.expectEqualStrings("Published Dawn", done.completed);
    try t.expectEqualStrings("Dawn", &host.published);
    try t.expectEqualStrings("b", run.messages()[4].tool.call_id);
    try t.expectError(error.StaleApproval, run.answer(pending.operation, true));
    try t.expectError(error.AlreadyStarted, run.start(&prompt));
    try t.expectEqual(1, host.writes);
    try t.expectEqual(3, host.posts);
}

test "approval is scoped to one position and a partial batch never reaches the model" {
    var host: Host = .{ .first = envelope(write_call ++ "," ++ next_call) };
    var run = try host.initRun(.{});
    defer run.deinit();
    const one = (try run.start(&prompt)).approval;
    const two = (try run.answer(one.operation, true)).approval;
    try t.expectEqual(1, host.posts);
    try t.expectEqual(2, two.plan.version);
    try t.expectError(error.StaleApproval, run.answer(one.operation, true));
    _ = try run.answer(two.operation, false);
    try t.expectEqual(1, host.writes);
    try t.expectEqual(2, host.posts);
    try t.expectEqualStrings("b", run.messages()[2].tool.call_id);
    try t.expectEqualStrings("c", run.messages()[3].tool.call_id);
    try t.expect(run.messages()[3].tool.is_error);
}

test "denial, expiry, revocation, price, canonical argument and version changes do not write" {
    const Change = enum { deny, expire, revoke, cost, title, version };
    for (std.enums.values(Change)) |change| {
        var host: Host = .{};
        var run = try host.initRun(.{ .approval_ms = if (change == .expire) 0 else 60_000 });
        defer run.deinit();
        const pending = (try run.start(&prompt)).approval;
        switch (change) {
            .deny, .expire => {},
            .revoke => host.permitted = false,
            .cost => host.cost += 1,
            .title => host.title = "Dusk".*,
            .version => host.version += 1,
        }
        const done = try run.answer(pending.operation, change != .deny);
        try t.expectEqualStrings("Not published", done.completed);
        try t.expect(run.messages()[2].tool.is_error);
        try t.expectError(error.StaleApproval, run.answer(pending.operation, true));
        try t.expectEqual(0, host.writes);
    }
}

test "unknown, outside scope and invalid business input close each original ID" {
    var host: Host = .{ .first = envelope(policy_batch) };
    var run = try host.initRun(.{});
    defer run.deinit();
    _ = try run.start(&prompt);
    const reasons = [_][]const u8{ "unknown tool", "outside resource scope", "invalid arguments" };
    for (reasons, 0..) |reason, i| {
        const item = run.messages()[2 + i].tool;
        try t.expectEqualStrings("xyz"[i .. i + 1], item.call_id);
        try t.expectEqualStrings(reason, item.text);
        try t.expect(item.is_error);
    }
    try t.expectEqual(0, host.writes);
    try t.expectEqual(2, host.posts);
}

test "duplicate IDs and malformed later arguments reject the entire batch" {
    for ([_][]const u8{ envelope(read_call ++ "," ++ read_call), envelope(bad_batch) }) |first| {
        var host: Host = .{ .first = first };
        var run = try host.initRun(.{});
        defer run.deinit();
        try t.expectError(error.InvalidResponse, run.start(&prompt));
        try t.expectEqual(0, host.reads + host.writes);
        try t.expectEqual(1, host.posts);
    }
}

test "model, batch and tool limits stop before the next disallowed action" {
    var host: Host = .{ .first = envelope(read_call) };
    var run = try host.initRun(.{ .steps = 1 });
    defer run.deinit();
    try t.expect((try run.start(&prompt)).limited == .steps);
    try t.expectEqual(1, host.posts);
    try t.expectEqual(1, host.reads);
    for ([_]bool{ false, true }) |per_tool| {
        var other: Host = .{
            .first = envelope(read_call ++ "," ++ write_call),
            .read_limit = if (per_tool) 0 else 1,
        };
        var limited = try other.initRun(.{ .calls = if (per_tool) 2 else 1 });
        defer limited.deinit();
        const stop = try limited.start(&prompt);
        try t.expect(if (per_tool) stop.limited == .tool else stop.limited == .calls);
        try t.expectEqual(0, other.reads + other.writes);
        try t.expectEqual(1, other.posts);
    }
}

test "cancellation during a tool and result overflow suppress the next model request" {
    for ([_]bool{ false, true }) |cancel| {
        var host: Host = .{ .first = envelope(read_call), .stop_on_read = cancel };
        var run = try host.initRun(.{ .result_bytes = if (cancel) 32 else 3 });
        defer run.deinit();
        try t.expectError(if (cancel) error.Canceled else error.ResultTooLarge, run.start(&prompt));
        try t.expectEqual(1, host.posts);
        try t.expectEqual(0, host.writes);
    }
}

test "a canceled pending run rejects approval without publishing or requesting a reply" {
    var host: Host = .{};
    var run = try host.initRun(.{});
    defer run.deinit();
    const op = (try run.start(&prompt)).approval.operation;
    host.cancel.cancel();
    try t.expectError(error.Canceled, run.answer(op, true));
    try t.expectError(error.StaleApproval, run.answer(op, true));
    try t.expectEqual(0, host.writes);
    try t.expectEqual(1, host.posts);
}

test "host can reject a complete response before the first tool action" {
    var host: Host = .{ .first = envelope(read_call), .reject = true };
    var run = try host.initRun(.{});
    defer run.deinit();
    try t.expectError(error.Refused, run.start(&prompt));
    try t.expectEqual(0, host.reads);
    try t.expectEqual(1, host.posts);
}

test "lost receipt consumes approval before the side effect and is never replayed" {
    var host: Host = .{ .fail_commit = true };
    var run = try host.initRun(.{});
    defer run.deinit();
    const op = (try run.start(&prompt)).approval.operation;
    try t.expectError(error.ReceiptLost, run.answer(op, true));
    try t.expectError(error.StaleApproval, run.answer(op, true));
    try t.expectEqual(1, host.writes);
    try t.expectEqual(1, host.posts);
}
