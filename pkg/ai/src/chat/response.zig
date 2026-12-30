//! One candidate; SSE events and complete JSON responses share the same final checks.
const std = @import("std");
const Sse = @import("zigui_net").Sse;
const native = @import("native.zig");
const api = @import("../types.zig");
const Error = api.Error;
const Value = std.json.Value;
const eql = std.mem.eql;
const max_body = 8 * 1024 * 1024;
const Partial = struct {
    id: ?[]const u8 = null,
    name: ?[]const u8 = null,
    arguments: std.ArrayList(u8) = .empty,
};

pub fn field(value: Value, name: []const u8) Value {
    return if (value == .object) value.object.get(name) orelse .null else .null;
}

pub fn string(value: Value) Error![]const u8 {
    return if (value == .string) value.string else error.InvalidResponse;
}

pub fn number(value: Value) Error!u64 {
    if (value != .number_string) return error.InvalidResponse;
    const raw = value.number_string;
    for (raw) |c| if (!std.ascii.isDigit(c)) return error.InvalidResponse;
    return std.fmt.parseInt(u64, raw, 10) catch error.InvalidResponse;
}

fn merge(a: std.mem.Allocator, dst: *?[]const u8, value: Value, is_id: bool) Error!void {
    if (value == .null) return;
    const bytes = try string(value);
    if (!(if (is_id) api.validId(bytes) else api.validName(bytes))) return error.InvalidResponse;
    if (dst.*) |prior| {
        if (!eql(u8, bytes, prior)) return error.InvalidResponse;
    } else dst.* = try a.dupe(u8, bytes);
}

pub const Decoder = struct {
    a: std.mem.Allocator,
    io: std.Io,
    cancel: *const api.CancelToken,
    budget: *const api.CancelToken,
    sink: ?api.EventSink,
    protocol: api.Protocol = .openai_chat,
    state: native.State = .{},
    citations: std.ArrayList(api.Citation) = .empty,
    sse: Sse,
    body: std.ArrayList(u8) = .empty,
    received: usize = 0,
    arena: std.heap.ArenaAllocator,
    text: std.ArrayList(u8) = .empty,
    calls: [api.max_calls]Partial = @splat(.{}),
    count: usize = 0,
    args_size: usize = 0,
    usage: @FieldType(api.Response, "usage") = .{},
    reason: ?@FieldType(api.Response, "finish") = null,
    done: bool = false,
    failure: ?Error = null,

    pub fn init(
        a: std.mem.Allocator,
        io: std.Io,
        cancel: *const api.CancelToken,
        budget: *const api.CancelToken,
        sink: ?api.EventSink,
    ) Decoder {
        return .{
            .a = a,
            .io = io,
            .cancel = cancel,
            .budget = budget,
            .sink = sink,
            .sse = .init(a),
            .arena = .init(a),
        };
    }

    pub fn deinit(self: *Decoder) void {
        self.arena.deinit();
        self.sse.deinit();
        self.body.deinit(self.a);
    }

    fn check(self: *Decoder) Error!void {
        try self.cancel.check(self.io);
        try self.budget.check(self.io);
    }

    pub fn chunk(ctx: *anyopaque, bytes: []const u8) bool {
        const self: *Decoder = @ptrCast(@alignCast(ctx));
        if (self.failure != null) return false;
        self.feed(bytes) catch |err| {
            self.failure = err;
            return false;
        };
        return true;
    }

    pub fn feed(self: *Decoder, bytes: []const u8) Error!void {
        try self.check();
        if (bytes.len > max_body - self.received) return error.ResponseTooLarge;
        self.received += bytes.len;
        if (self.sink == null) return self.body.appendSlice(self.a, bytes);
        var iter = self.sse.feed(bytes);
        while (iter.next() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.EventTooLarge => return error.ResponseTooLarge,
        }) |event| {
            try self.check();
            if (self.sse.invalid_utf8 or self.done) return error.InvalidResponse;
            if (eql(u8, event.event, "error")) return error.ProviderFailed;
            if (eql(u8, event.data, "[DONE]")) {
                if (self.protocol != .openai_chat) return error.IncompleteResponse;
                self.done = true;
                continue;
            }
            try self.consume(event.data);
        }
    }

    fn consume(self: *Decoder, bytes: []const u8) Error!void {
        const parsed = try api.object(self.a, bytes);
        defer parsed.deinit();
        const root = parsed.value;
        if (field(root, "error") != .null) return error.ProviderFailed;
        if (self.protocol != .openai_chat) return self.state.consume(self, root);
        const usage = field(root, "usage");
        if (usage != .null) {
            if (usage != .object) return error.InvalidResponse;
            const input = field(usage, "prompt_tokens");
            const output = field(usage, "completion_tokens");
            if (input != .null) self.usage.input = try number(input);
            if (output != .null) self.usage.output = try number(output);
            const cached = field(field(usage, "prompt_tokens_details"), "cached_tokens");
            if (cached != .null) self.usage.cache_read = try number(cached);
        }
        const choices = field(root, "choices");
        if (self.sink != null and usage != .null and choices == .null) return;
        if (choices != .array) return error.InvalidResponse;
        if (self.sink != null and choices.array.items.len == 0 and usage != .null) return;
        if (choices.array.items.len != 1 or self.reason != null) return error.InvalidResponse;
        const choice = choices.array.items[0];
        if (choice != .object) return error.InvalidResponse;
        const index = field(choice, "index");
        if (index != .null and try number(index) != 0) return error.InvalidResponse;
        const reason = field(choice, "finish_reason");
        if (reason != .null) {
            const tag = try string(reason);
            self.reason = if (eql(u8, tag, "stop")) .stop else if (eql(u8, tag, "tool_calls"))
                .tool_calls
            else
                return error.IncompleteResponse;
        }
        const message = field(choice, if (self.sink != null) "delta" else "message");
        if (message == .null and self.sink != null and self.reason != null) return;
        if (message != .object) return error.InvalidResponse;
        if (field(message, "refusal") != .null) return error.IncompleteResponse;
        const role = field(message, "role");
        if (role != .null and !eql(u8, try string(role), "assistant")) return error.InvalidResponse;
        const calls = field(message, "tool_calls");
        if (calls != .null) {
            if (calls != .array) return error.InvalidResponse;
            for (calls.array.items, 0..) |call, position| try self.appendCall(call, position);
        }
        const content = field(message, "content");
        if (content != .null) try self.emit(try string(content));
    }

    pub fn emit(self: *Decoder, part: []const u8) Error!void {
        if (part.len == 0) return;
        try self.text.appendSlice(self.arena.allocator(), part);
        try self.check();
        if (self.sink) |sink| if (!sink.on_text(sink.ptr, part)) return error.Canceled;
    }

    fn appendCall(self: *Decoder, call: Value, position: usize) Error!void {
        const raw_index = field(call, "index");
        const index = if (self.sink != null) try number(raw_index) else position;
        if (index >= self.calls.len) return error.ResponseTooLarge;
        if (self.sink == null and raw_index != .null and try number(raw_index) != position)
            return error.InvalidResponse;
        const entry = &self.calls[@intCast(index)];
        self.count = @max(self.count, @as(usize, @intCast(index)) + 1);
        const kind = field(call, "type");
        if (kind != .null and !eql(u8, try string(kind), "function")) return error.InvalidResponse;
        const func = field(call, "function");
        if (func != .object) return error.InvalidResponse;
        const value = field(func, "arguments");
        try self.addArguments(entry, field(call, "id"), field(func, "name"), if (value == .null) "" else try string(value));
    }

    pub fn startCall(self: *Decoder, id: Value, name: Value, args: []const u8) Error!void {
        if (self.count == self.calls.len) return error.ResponseTooLarge;
        try self.addArguments(&self.calls[self.count], id, name, args);
        self.count += 1;
    }

    pub fn extendCall(self: *Decoder, bytes: []const u8) Error!void {
        if (self.count == 0) return error.InvalidResponse;
        try self.addArguments(&self.calls[self.count - 1], .null, .null, bytes);
    }

    fn addArguments(
        self: *Decoder,
        entry: *Partial,
        id: Value,
        name: Value,
        bytes: []const u8,
    ) Error!void {
        const a = self.arena.allocator();
        try merge(a, &entry.id, id, true);
        try merge(a, &entry.name, name, false);
        if (bytes.len > api.max_arguments - entry.arguments.items.len or
            bytes.len > api.max_batch - self.args_size) return error.ResponseTooLarge;
        self.args_size += bytes.len;
        try entry.arguments.appendSlice(a, bytes);
    }

    /// Call once after successful HTTP EOF. Transfer all accumulated data as one owner.
    pub fn finish(self: *Decoder) Error!api.Response {
        try self.check();
        if (self.sink == null) {
            try self.consume(self.body.items);
        } else if (self.sse.unfinished() or self.sse.invalid_utf8) return error.IncompleteResponse;
        if (self.protocol != .openai_chat and !self.done) return error.IncompleteResponse;
        const reason = self.reason orelse if (self.done and self.count == 0)
            @as(@FieldType(api.Response, "finish"), .stop)
        else
            return error.IncompleteResponse;
        if ((reason == .tool_calls) != (self.count != 0)) return error.IncompleteResponse;
        if (self.count != 0 and self.sink != null and !self.done) return error.IncompleteResponse;
        if (self.count == 0 and self.text.items.len == 0) return error.IncompleteResponse;
        const calls = try self.arena.allocator().alloc(api.Call, self.count);
        for (calls, self.calls[0..self.count], 0..) |*call, entry, i| {
            const id = entry.id orelse return error.IncompleteResponse;
            for (calls[0..i]) |prior| if (eql(u8, id, prior.id)) return error.InvalidResponse;
            const doc = try api.object(self.a, entry.arguments.items);
            doc.deinit();
            call.* = .{
                .id = id,
                .name = entry.name orelse return error.IncompleteResponse,
                .arguments = entry.arguments.items,
            };
        }
        try self.check();
        const arena = self.arena;
        self.arena = .init(self.a);
        return .{
            .arena = arena,
            .text = self.text.items,
            .calls = calls,
            .citations = self.citations.items,
            .usage = self.usage,
            .finish = reason,
        };
    }
};
