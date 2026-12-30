//! Responses commits the final output envelope. Messages commits indexed content blocks.
const std = @import("std");
const api = @import("../types.zig");
const common = @import("response.zig");
const Decoder = common.Decoder;
const Error = api.Error;
const Value = std.json.Value;
const field = common.field;
const string = common.string;
const number = common.number;
const eql = std.mem.eql;
const Evidence = @import("evidence.zig").Evidence;

fn is(value: Value, tag: []const u8) bool {
    const kind = field(value, "type");
    return kind == .string and eql(u8, kind.string, tag);
}

fn list(value: Value) Error![]const Value {
    return if (value == .array) value.array.items else error.InvalidResponse;
}

fn update(dst: *?u64, value: Value) Error!void {
    if (value != .null) dst.* = try number(value);
}

fn usage(d: *Decoder, root: Value) Error!void {
    const u = field(root, "usage");
    if (u == .null) return;
    if (u != .object) return error.InvalidResponse;
    try update(&d.usage.input, field(u, "input_tokens"));
    try update(&d.usage.output, field(u, "output_tokens"));
    if (d.protocol == .anthropic_messages) {
        try update(&d.usage.cache_read, field(u, "cache_read_input_tokens"));
        try update(&d.usage.cache_write, field(u, "cache_creation_input_tokens"));
    } else {
        try update(&d.usage.cache_read, field(field(u, "input_tokens_details"), "cached_tokens"));
    }
}

fn stop(d: *Decoder, reason: Value) Error!void {
    if (reason == .null or d.reason != null) return error.IncompleteResponse;
    const tag = try string(reason);
    d.reason = if (eql(u8, tag, "tool_use")) .tool_calls else if (eql(u8, tag, "end_turn") or
        eql(u8, tag, "stop_sequence")) .stop else return error.IncompleteResponse;
}

fn checkDepth(value: Value, remaining: usize) Error!void {
    if (remaining == 0) return error.ResponseTooLarge;
    switch (value) {
        .object => |obj| for (obj.values()) |child| try checkDepth(child, remaining - 1),
        .array => |arr| for (arr.items) |child| try checkDepth(child, remaining - 1),
        else => {},
    }
}

const Pending = struct {
    index: u64,
    item_id: []const u8,
    id: []const u8,
    name: []const u8,
    args: std.ArrayList(u8) = .empty,
    sealed: bool = false,
};
const Block = enum { text, tool, other };

pub const State = struct {
    evidence: Evidence = .{},
    pending: [api.max_calls]Pending = undefined,
    pending_len: usize = 0,
    pending_bytes: usize = 0,
    started: bool = false,
    next_index: u64 = 0,
    block: ?Block = null,
    initial_args: bool = false,

    pub fn consume(self: *State, d: *Decoder, root: Value) Error!void {
        if (is(root, "error")) return error.ProviderFailed;
        if (d.protocol == .openai_responses) return self.responses(d, root);
        return self.messages(d, root);
    }

    fn checkItem(item: Value) Error!void {
        const status = field(item, "status");
        if (status != .null and !eql(u8, try string(status), "completed"))
            return error.IncompleteResponse;
        if (is(item, "message")) {
            for (try list(field(item, "content"))) |part| {
                if (is(part, "refusal")) return error.IncompleteResponse;
            }
        }
    }

    fn pendingAt(self: *State, index: u64) ?*Pending {
        for (self.pending[0..self.pending_len]) |*p| if (p.index == index) return p;
        return null;
    }

    fn addPending(self: *State, d: *Decoder, event: Value, item: Value) Error!void {
        const index = try number(field(event, "output_index"));
        const item_id = try string(field(item, "id"));
        const id = try string(field(item, "call_id"));
        const name = try string(field(item, "name"));
        if (!api.validId(item_id) or !api.validId(id) or !api.validName(name))
            return error.InvalidResponse;
        if (self.pending_len == api.max_calls) return error.ResponseTooLarge;
        for (self.pending[0..self.pending_len]) |p| {
            if (p.index == index or eql(u8, p.item_id, item_id) or eql(u8, p.id, id))
                return error.InvalidResponse;
        }
        const a = d.arena.allocator();
        self.pending[self.pending_len] = .{
            .index = index,
            .item_id = try a.dupe(u8, item_id),
            .id = try a.dupe(u8, id),
            .name = try a.dupe(u8, name),
        };
        self.pending_len += 1;
    }

    fn append(self: *State, d: *Decoder, p: *Pending, data: []const u8) Error!void {
        if (data.len > api.max_arguments - p.args.items.len or
            data.len > api.max_batch - self.pending_bytes) return error.ResponseTooLarge;
        self.pending_bytes += data.len;
        try p.args.appendSlice(d.arena.allocator(), data);
    }

    fn arguments(self: *State, d: *Decoder, event: Value, final: bool) Error!void {
        const p = self.pendingAt(try number(field(event, "output_index"))) orelse
            return error.InvalidResponse;
        if (p.sealed or !eql(u8, p.item_id, try string(field(event, "item_id"))))
            return error.InvalidResponse;
        const data = try string(field(event, if (final) "arguments" else "delta"));
        p.sealed = final;
        if (final and p.args.items.len != 0) {
            if (!eql(u8, data, p.args.items)) return error.InvalidResponse;
            return;
        }
        try self.append(d, p, data);
    }

    fn checkPending(p: *const Pending, item: Value) Error!void {
        if (!is(item, "function_call") or !eql(u8, try string(field(item, "id")), p.item_id) or
            !eql(u8, try string(field(item, "call_id")), p.id) or
            !eql(u8, try string(field(item, "name")), p.name)) return error.InvalidResponse;
        if ((p.sealed or p.args.items.len != 0) and
            !eql(u8, try string(field(item, "arguments")), p.args.items))
            return error.InvalidResponse;
    }

    fn responses(self: *State, d: *Decoder, event: Value) Error!void {
        var root = event;
        if (d.sink != null) {
            const kind = try string(field(event, "type"));
            const envelope = field(event, "response");
            if (eql(u8, kind, "response.failed") or field(envelope, "error") != .null)
                return error.ProviderFailed;
            if (eql(u8, kind, "response.incomplete") or
                std.mem.startsWith(u8, kind, "response.refusal.")) return error.IncompleteResponse;
            if (eql(u8, kind, "response.output_text.delta"))
                return d.emit(try string(field(event, "delta")));
            if (eql(u8, kind, "response.output_text.annotation.added"))
                return self.evidence.add(d, field(event, "annotation"), "url_citation");
            if (eql(u8, kind, "response.content_part.done")) {
                const part = field(event, "part");
                if (is(part, "refusal")) return error.IncompleteResponse;
                return self.evidence.part(d, part);
            }
            if (eql(u8, kind, "response.output_item.added")) {
                const item = field(event, "item");
                if (is(item, "function_call")) {
                    try self.addPending(d, event, item);
                    const initial = field(item, "arguments");
                    if (initial != .null) try self.append(
                        d,
                        &self.pending[self.pending_len - 1],
                        try string(initial),
                    );
                }
                return;
            }
            if (eql(u8, kind, "response.function_call_arguments.delta"))
                return self.arguments(d, event, false);
            if (eql(u8, kind, "response.function_call_arguments.done"))
                return self.arguments(d, event, true);
            if (eql(u8, kind, "response.output_item.done")) {
                const item = field(event, "item");
                try checkItem(item);
                if (is(item, "function_call")) {
                    const index = try number(field(event, "output_index"));
                    if (self.pendingAt(index) == null) try self.addPending(d, event, item);
                    const p = self.pendingAt(index).?;
                    try checkPending(p, item);
                    if (!p.sealed and p.args.items.len == 0)
                        try self.append(d, p, try string(field(item, "arguments")));
                    p.sealed = true;
                }
                return self.evidence.item(d, item);
            }
            if (!eql(u8, kind, "response.completed")) return;
            root = envelope;
        }
        const status = try string(field(root, "status"));
        if (eql(u8, status, "failed")) return error.ProviderFailed;
        if (!eql(u8, status, "completed")) return error.IncompleteResponse;
        try usage(d, root);
        const output = field(root, "output");
        const items: []const Value = if (output == .null and d.sink != null)
            &.{}
        else
            try list(output);
        for (self.pending[0..self.pending_len]) |*p| {
            if (p.index >= items.len) return error.IncompleteResponse;
            try checkPending(p, items[@intCast(p.index)]);
        }
        const streamed = d.text.items.len != 0;
        var offset: usize = 0;
        for (items) |item| {
            if (item != .object) return error.InvalidResponse;
            try checkItem(item);
            try self.evidence.item(d, item);
            if (is(item, "function_call")) {
                try d.startCall(field(item, "call_id"), field(item, "name"), try string(field(item, "arguments")));
            } else if (is(item, "message")) {
                for (try list(field(item, "content"))) |part| {
                    if (!is(part, "output_text")) continue;
                    const bytes = try string(field(part, "text"));
                    if (streamed) {
                        if (!std.mem.startsWith(u8, d.text.items[offset..], bytes))
                            return error.InvalidResponse;
                        offset += bytes.len;
                    } else try d.emit(bytes);
                }
            }
        }
        if (offset != 0 and offset != d.text.items.len) return error.IncompleteResponse;
        d.reason = if (d.count == 0) .stop else .tool_calls;
        d.done = true;
    }

    fn startBlock(self: *State, d: *Decoder, block: Value, stream: bool) Error!Block {
        const kind = try string(field(block, "type"));
        try self.evidence.part(d, block);
        if (eql(u8, kind, "refusal")) return error.IncompleteResponse;
        if (eql(u8, kind, "text")) {
            try d.emit(try string(field(block, "text")));
            return .text;
        }
        if (!eql(u8, kind, "tool_use")) return .other;
        const input = field(block, "input");
        if (input != .object) return error.InvalidResponse;
        self.initial_args = !stream or input.object.count() != 0;
        try d.startCall(field(block, "id"), field(block, "name"), "");
        if (self.initial_args) {
            try checkDepth(input, 64);
            const bytes = try std.json.Stringify.valueAlloc(d.a, input, .{});
            defer d.a.free(bytes);
            try d.extendCall(bytes);
        }
        return .tool;
    }

    fn messages(self: *State, d: *Decoder, event: Value) Error!void {
        if (d.sink == null) {
            try usage(d, event);
            try stop(d, field(event, "stop_reason"));
            for (try list(field(event, "content"))) |part| _ = try self.startBlock(d, part, false);
            d.done = true;
        } else {
            const kind = try string(field(event, "type"));
            if (eql(u8, kind, "ping")) return;
            if (eql(u8, kind, "message_start")) {
                if (self.started) return error.InvalidResponse;
                self.started = true;
                const msg = field(event, "message");
                if (msg != .object or field(msg, "error") != .null) return error.InvalidResponse;
                return usage(d, msg);
            }
            if (!self.started) return error.IncompleteResponse;
            if (eql(u8, kind, "message_stop")) {
                if (self.block != null or d.reason == null) return error.IncompleteResponse;
                d.done = true;
            } else if (d.reason != null) {
                return error.InvalidResponse;
            } else if (eql(u8, kind, "message_delta")) {
                if (self.block != null) return error.IncompleteResponse;
                try usage(d, event);
                return stop(d, field(field(event, "delta"), "stop_reason"));
            } else if (std.mem.startsWith(u8, kind, "content_block_")) {
                if (try number(field(event, "index")) != self.next_index)
                    return error.InvalidResponse;
                if (eql(u8, kind, "content_block_start")) {
                    if (self.block != null) return error.InvalidResponse;
                    self.block = try self.startBlock(d, field(event, "content_block"), true);
                    return;
                }
                const block = self.block orelse return error.InvalidResponse;
                if (eql(u8, kind, "content_block_stop")) {
                    if (block == .tool and d.calls[d.count - 1].arguments.items.len == 0)
                        try d.extendCall("{}");
                    self.block = null;
                    self.next_index += 1;
                    return;
                }
                if (!eql(u8, kind, "content_block_delta")) return error.InvalidResponse;
                const delta = field(event, "delta");
                if (block == .other) return;
                if (block == .tool) {
                    if (!is(delta, "input_json_delta") or self.initial_args)
                        return error.InvalidResponse;
                    return d.extendCall(try string(field(delta, "partial_json")));
                }
                if (is(delta, "citations_delta"))
                    return self.evidence.add(
                        d,
                        field(delta, "citation"),
                        "web_search_result_location",
                    );
                if (!is(delta, "text_delta")) return error.InvalidResponse;
                return d.emit(try string(field(delta, "text")));
            } else return;
        }
        if (d.usage.input) |input| {
            const sum = @as(u128, input) + (d.usage.cache_read orelse 0) +
                (d.usage.cache_write orelse 0);
            d.usage.input = std.math.cast(u64, sum) orelse return error.InvalidResponse;
        }
    }
};
