//! Deterministic partitions and malformed inputs; no sockets are needed for the codec.
const std = @import("std");
const api = @import("../types.zig");
const request = @import("request.zig");
const Decoder = @import("response.zig").Decoder;
const t = std.testing;
const a = t.allocator;

const text = "data: {\"choices\":[{\"delta\":{\"content\":\"开始\"}}]}\r\n\r\n";
const done = "data: [DONE]\r\n\r\n";
const end = "data: {\"choices\":[{\"finish_reason\":\"tool_calls\"}]}\n\n";
const usage = "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":12,\"completion_tokens\":0}}\n\n";
const calls =
    \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"a","function":{"name":"asset","arguments":"{\"asset\":\""}}]}}]}
    \\
    \\data: {"choices":[{"delta":{"tool_calls":[{"index":1,"id":"b","function":{"name":"page","arguments":"{\"page\":"}}]}}]}
    \\
    \\data: {"choices":[{"delta":{"tool_calls":[{"index":1,"function":{"arguments":"2}"}},{"index":0,"function":{"arguments":"产品图\"}"}}]}}]}
    \\
    \\
;

const Capture = struct {
    seen: usize = 0,
    stop: bool = false,

    fn onText(ptr: *anyopaque, bytes: []const u8) bool {
        const self: *Capture = @ptrCast(@alignCast(ptr));
        self.seen += bytes.len;
        return !self.stop;
    }

    fn sink(self: *Capture) api.EventSink {
        return .{ .ptr = self, .on_text = onText };
    }
};

fn decode(input: []const u8, size: usize, capture: ?*Capture) !api.Response {
    const cancel: api.CancelToken = .{};
    var state = Decoder.init(a, t.io, &cancel, &cancel, if (capture) |c| c.sink() else null);
    defer state.deinit();
    var offset: usize = 0;
    while (offset < input.len) : (offset += size) {
        try state.feed(input[offset..@min(offset + size, input.len)]);
    }
    return state.finish();
}

test "two interleaved calls survive split JSON, Chinese scalars, CRLF and late usage" {
    const wire = text ++ calls ++ end ++ usage ++ done;
    const full =
        \\{"choices":[{"message":{"content":"开始","tool_calls":[
        \\{"id":"a","function":{"name":"asset","arguments":"{\"asset\":\"产品图\"}"}},
        \\{"id":"b","function":{"name":"page","arguments":"{\"page\":2}"}}]},
        \\"finish_reason":"tool_calls"}],"usage":{"prompt_tokens":12,"completion_tokens":0}}
    ;
    var ordinary = try decode(full, 5, null);
    defer ordinary.deinit();
    try t.expectEqual(.tool_calls, ordinary.finish);
    try t.expectEqualStrings("开始", ordinary.text);
    try t.expectEqual(2, ordinary.calls.len);
    try t.expectEqualStrings("a", ordinary.calls[0].id);
    try t.expectEqualStrings("{\"asset\":\"产品图\"}", ordinary.calls[0].arguments);
    try t.expectEqualStrings("b", ordinary.calls[1].id);
    try t.expectEqualStrings("{\"page\":2}", ordinary.calls[1].arguments);
    for ([_]usize{ 1, 2, 7, text.len - 1, wire.len }) |size| {
        var capture: Capture = .{};
        var response = try decode(wire, size, &capture);
        defer response.deinit();
        try t.expectEqualDeep(ordinary.calls, response.calls);
        try t.expectEqualStrings(ordinary.text, response.text);
        try t.expectEqual(ordinary.text.len, capture.seen);
        try t.expectEqual(12, response.usage.input.?);
        try t.expectEqual(0, response.usage.output.?);
    }
}

fn call(comptime index: []const u8, comptime id: []const u8, comptime args: []const u8) []const u8 {
    return "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":" ++ index ++
        ",\"id\":\"" ++ id ++ "\",\"function\":{\"name\":\"read\",\"arguments\":\"" ++ args ++
        "\"}}]}}]}\n\n";
}

test "a partial, ambiguous or failed batch never produces executable calls" {
    var capture: Capture = .{};
    const one = comptime call("0", "x", "{}");
    const failure = "data: {\"error\":{\"message\":\"private\"}}\n\n";
    for (comptime [_][]const u8{
        text,
        calls,
        calls ++ end,
        calls ++ done,
        end ++ done,
        one ++ end ++ "data: [DONE]\n",
        one ++ end ++ done ++ "data: {",
        call("1", "x", "{}") ++ end ++ done,
        text ++ "data: {\"choices\":[{\"finish_reason\":\"length\"}]}\n\n" ++ done,
    }) |bytes| try t.expectError(error.IncompleteResponse, decode(bytes, 11, &capture));
    for (comptime [_][]const u8{
        one ++ call("1", "x", "{}"),
        one ++ call("0", "y", "{}"),
        call("0", "a", "[1]"),
        call("0", "a", "{"),
        call("0", "a", "{}{}"),
        call("0", "a", "{\\\"x\\\":1,\\\"x\\\":2}"),
        call("0", "a", "{\\\"x\\\":\\\"\xff\\\"}"),
    }) |bytes| {
        const wire = try std.mem.concat(a, u8, &.{ bytes, end, done });
        defer a.free(wire);
        try t.expectError(error.InvalidResponse, decode(wire, 3, &capture));
    }
    try t.expectError(error.ProviderFailed, decode(one ++ end ++ failure, 31, &capture));
    try t.expectError(error.InvalidResponse, decode(one ++ end ++ done ++ failure, 7, &capture));
    try t.expectError(error.ResponseTooLarge, decode(call("16", "a", "{}"), 1, &capture));
}

test "per-call and aggregate argument limits apply across fragments" {
    const cancel: api.CancelToken = .{};
    var capture: Capture = .{};
    var state = Decoder.init(a, t.io, &cancel, &cancel, capture.sink());
    defer state.deinit();
    const part: [api.max_arguments / 2]u8 = @splat(' ');
    const first = call("0", "a", &part);
    try state.feed(first);
    try state.feed(first);
    try t.expectError(error.ResponseTooLarge, state.feed(call("0", "a", " ")));
    var batch = Decoder.init(a, t.io, &cancel, &cancel, capture.sink());
    defer batch.deinit();
    inline for (.{ "0", "1", "2", "3" }) |index| {
        try batch.feed(call(index, index, &part));
        try batch.feed(call(index, index, &part));
    }
    try t.expectError(error.ResponseTooLarge, batch.feed(call("4", "4", "{}")));
}

test "canceling the first delta stops dispatch even inside one chunk" {
    var capture: Capture = .{ .stop = true };
    try t.expectError(error.Canceled, decode(text ++ text ++ done, 4096, &capture));
    try t.expectEqual("开始".len, capture.seen);
    capture.stop = false;
    var result = try decode(text ++ done, 1, &capture);
    defer result.deinit();
    try t.expect(result.usage.input == null and result.usage.output == null);
}

test "API roots keep explicit prefixes, pin localhost and reject operation paths" {
    inline for (.{
        .{ api.Protocol.openai_chat, "/chat/completions" },
        .{ api.Protocol.openai_responses, "/responses" },
        .{ api.Protocol.anthropic_messages, "/messages" },
    }) |route| {
        for ([_][2][]const u8{
            .{ "https://example.invalid", "https://example.invalid/v1" ++ route[1] },
            .{ "https://example.invalid/v1/", "https://example.invalid/v1" ++ route[1] },
            .{ "https://example.invalid/team/v1", "https://example.invalid/team/v1" ++ route[1] },
            .{ "http://localhost:9999/a/", "http://127.0.0.1:9999/a" ++ route[1] },
        }) |pair| {
            const actual = try request.endpoint(a, pair[0], route[0]);
            defer a.free(actual);
            try t.expectEqualStrings(pair[1], actual);
        }
        for ([_][]const u8{
            "http://relay.invalid",
            "http://localhost.invalid",
            "http://127.0.0.1@bad.invalid",
            "https://relay.invalid/v1/models/",
            "https://relay.invalid/chat/completions",
            "https://relay.invalid/team/responses/",
            "https://relay.invalid/v1/MESSAGES",
            "https://relay.invalid?key=x",
            "https://relay.invalid/#fragment",
            "file:///tmp",
        }) |bad| try t.expectError(error.InvalidEndpoint, request.endpoint(a, bad, route[0]));
    }
}

test "text and image capabilities and exact tool result pairing are required before POST" {
    const cancel: api.CancelToken = .{};
    var req: api.Request = .{
        .target = .{ .base_url = "https://relay.invalid", .key = null, .model = "m" },
        .cancel = &cancel,
        .messages = &.{.{ .user = .{ .text = "图", .images = &.{.{
            .format = .png,
            .bytes = "\x89PNG\r\n\x1a\n",
        }} } }},
    };
    try t.expectError(error.UnsupportedCapability, request.encode(a, req, false));
    req.target.vision = true;
    req.tools = &.{.{ .name = "read", .description = "file", .parameters = "{}" }};
    try t.expectError(error.UnsupportedCapability, request.encode(a, req, false));
    req.target.tools = true;
    try t.expectError(error.UnsupportedCapability, request.encode(a, req, true));
    const history = [_]api.Message{
        .{ .assistant = .{ .calls = &.{
            .{ .id = "a", .name = "read", .arguments = "{}" },
            .{ .id = "b", .name = "read", .arguments = "{}" },
        } } },
        .{ .tool = .{ .call_id = "b", .text = "ok" } },
        .{ .tool = .{ .call_id = "a", .text = "failed" } },
    };
    req.messages = history[0..2];
    try t.expectError(error.InvalidInput, request.encode(a, req, false));
    req.messages = &history;
    const bytes = try request.encode(a, req, false);
    defer a.free(bytes);
    const doc = try api.object(a, bytes);
    defer doc.deinit();
    const msgs = doc.value.object.get("messages").?.array.items;
    try t.expectEqualStrings("b", msgs[1].object.get("tool_call_id").?.string);
    try t.expectEqualStrings("failed", msgs[2].object.get("content").?.string);
}

const history_with_calls = [_]api.Message{
    .{ .system = "Keep it short." },
    .{ .user = .{ .text = "图", .images = &.{.{
        .format = .png,
        .bytes = "\x89PNG\r\n\x1a\n",
    }} } },
    .{ .assistant = .{ .text = "Checking", .calls = &.{
        .{ .id = "a", .name = "read", .arguments = "{\"path\":\"a\"}" },
        .{ .id = "b", .name = "read", .arguments = "{}" },
    } } },
    .{ .tool = .{ .call_id = "b", .text = "missing", .is_error = true } },
    .{ .tool = .{ .call_id = "a", .text = "file" } },
};

fn multimodalRequest(cancel: *const api.CancelToken, protocol: api.Protocol) api.Request {
    return .{
        .target = .{
            .protocol = protocol,
            .base_url = "https://relay.invalid",
            .key = null,
            .model = "m",
            .vision = true,
            .streaming = true,
            .tools = true,
            .web_search = true,
            .reasoning = true,
        },
        .cancel = cancel,
        .messages = &history_with_calls,
        .tools = &.{.{ .name = "read", .description = "file", .parameters = "{\"type\":\"object\"}" }},
        .web_search = protocol != .openai_chat,
        .effort = .high,
        .max_output = 256,
    };
}

const png_url = "data:image/png;base64,iVBORw0KGgo=";

test "Responses keeps input items, call IDs and outputs separate from Chat fields" {
    const cancel: api.CancelToken = .{};
    const req = multimodalRequest(&cancel, .openai_responses);
    const body = try request.encode(a, req, true);
    defer a.free(body);
    const doc = try api.object(a, body);
    defer doc.deinit();
    const fields = doc.value.object;
    try t.expect(fields.get("stream").?.bool);
    try t.expect(!fields.contains("stream_options") and !fields.contains("messages"));
    try t.expect(!fields.contains("parallel_tool_calls"));
    try t.expectEqualStrings("256", fields.get("max_output_tokens").?.number_string);
    try t.expectEqualStrings("high", fields.get("reasoning").?.object.get("effort").?.string);
    const tools = fields.get("tools").?.array.items;
    try t.expectEqualStrings("function", tools[0].object.get("type").?.string);
    try t.expectEqualStrings("read", tools[0].object.get("name").?.string);
    try t.expect(tools[0].object.get("parameters").? == .object);
    try t.expect(!tools[0].object.get("strict").?.bool);
    try t.expectEqualStrings("web_search", tools[1].object.get("type").?.string);
    const items = fields.get("input").?.array.items;
    try t.expectEqual(7, items.len);
    try t.expectEqualStrings("system", items[0].object.get("role").?.string);
    const parts = items[1].object.get("content").?.array.items;
    try t.expectEqualStrings("input_text", parts[0].object.get("type").?.string);
    try t.expectEqualStrings("input_image", parts[1].object.get("type").?.string);
    try t.expectEqualStrings(png_url, parts[1].object.get("image_url").?.string);
    try t.expectEqualStrings("Checking", items[2].object.get("content").?.string);
    try t.expectEqualStrings("function_call", items[3].object.get("type").?.string);
    try t.expectEqualStrings("a", items[3].object.get("call_id").?.string);
    try t.expectEqualStrings("{\"path\":\"a\"}", items[3].object.get("arguments").?.string);
    try t.expectEqualStrings("b", items[4].object.get("call_id").?.string);
    try t.expectEqualStrings("function_call_output", items[5].object.get("type").?.string);
    try t.expectEqualStrings("b", items[5].object.get("call_id").?.string);
    try t.expectEqualStrings("missing", items[5].object.get("output").?.string);
    try t.expectEqualStrings("a", items[6].object.get("call_id").?.string);
}

test "Messages lifts system and groups reversed results, including errors, into one user turn" {
    const cancel: api.CancelToken = .{};
    const req = multimodalRequest(&cancel, .anthropic_messages);
    const body = try request.encode(a, req, true);
    defer a.free(body);
    const doc = try api.object(a, body);
    defer doc.deinit();
    const fields = doc.value.object;
    try t.expectEqualStrings("Keep it short.", fields.get("system").?.string);
    try t.expectEqualStrings("256", fields.get("max_tokens").?.number_string);
    try t.expect(!fields.contains("stream_options"));
    try t.expectEqualStrings("adaptive", fields.get("thinking").?.object.get("type").?.string);
    try t.expectEqualStrings("high", fields.get("output_config").?.object.get("effort").?.string);
    const tools = fields.get("tools").?.array.items;
    try t.expect(tools[0].object.get("input_schema").? == .object);
    try t.expectEqualStrings("web_search_20250305", tools[1].object.get("type").?.string);
    try t.expectEqualStrings("web_search", tools[1].object.get("name").?.string);
    const messages = fields.get("messages").?.array.items;
    try t.expectEqual(3, messages.len);
    const parts = messages[0].object.get("content").?.array.items;
    try t.expectEqualStrings("text", parts[0].object.get("type").?.string);
    const source = parts[1].object.get("source").?.object;
    try t.expectEqualStrings("base64", source.get("type").?.string);
    try t.expectEqualStrings("image/png", source.get("media_type").?.string);
    try t.expectEqualStrings("iVBORw0KGgo=", source.get("data").?.string);
    const blocks = messages[1].object.get("content").?.array.items;
    try t.expectEqualStrings("Checking", blocks[0].object.get("text").?.string);
    try t.expectEqualStrings("tool_use", blocks[1].object.get("type").?.string);
    try t.expectEqualStrings("a", blocks[1].object.get("id").?.string);
    try t.expectEqualStrings("a", blocks[1].object.get("input").?.object.get("path").?.string);
    try t.expectEqualStrings("b", blocks[2].object.get("id").?.string);
    try t.expectEqualStrings("user", messages[2].object.get("role").?.string);
    const results = messages[2].object.get("content").?.array.items;
    try t.expectEqual(2, results.len);
    try t.expectEqualStrings("tool_result", results[0].object.get("type").?.string);
    try t.expectEqualStrings("b", results[0].object.get("tool_use_id").?.string);
    try t.expectEqualStrings("missing", results[0].object.get("content").?.string);
    try t.expect(results[0].object.get("is_error").?.bool);
    try t.expectEqualStrings("a", results[1].object.get("tool_use_id").?.string);
    try t.expect(!results[1].object.get("is_error").?.bool);
}

test "Chat retains nested images, tool declarations, effort and streaming usage" {
    const cancel: api.CancelToken = .{};
    const req = multimodalRequest(&cancel, .openai_chat);
    const body = try request.encode(a, req, true);
    defer a.free(body);
    const doc = try api.object(a, body);
    defer doc.deinit();
    const fields = doc.value.object;
    try t.expect(fields.get("stream_options").?.object.get("include_usage").?.bool);
    try t.expectEqualStrings("high", fields.get("reasoning_effort").?.string);
    const tool = fields.get("tools").?.array.items[0].object.get("function").?.object;
    try t.expectEqualStrings("read", tool.get("name").?.string);
    const messages = fields.get("messages").?.array.items;
    const parts = messages[1].object.get("content").?.array.items;
    try t.expectEqualStrings(png_url, parts[1].object.get("image_url").?.object.get("url").?.string);
    const batch = messages[2].object.get("tool_calls").?.array.items;
    try t.expectEqual(2, batch.len);
    try t.expectEqualStrings("b", batch[1].object.get("id").?.string);
}

test "Messages requires a turn and max_tokens; disabled thinking differs from omitted" {
    const cancel: api.CancelToken = .{};
    var req = multimodalRequest(&cancel, .anthropic_messages);
    req.max_output = null;
    req.messages = &.{.{ .user = .{ .text = "hello" } }};
    req.target.tools = false;
    req.tools = &.{};
    req.effort = .none;
    const body = try request.encode(a, req, false);
    defer a.free(body);
    const doc = try api.object(a, body);
    defer doc.deinit();
    const fields = doc.value.object;
    try t.expectEqualStrings("4096", fields.get("max_tokens").?.number_string);
    try t.expectEqualStrings("disabled", fields.get("thinking").?.object.get("type").?.string);
    try t.expect(!fields.contains("output_config") and !fields.contains("system"));
    try t.expectEqual(1, fields.get("tools").?.array.items.len);
    req.effort = .minimal;
    try t.expectError(error.UnsupportedCapability, request.encode(a, req, false));
    req.effort = null;
    req.web_search = false;
    const plain = try request.encode(a, req, false);
    defer a.free(plain);
    const inherited = try api.object(a, plain);
    defer inherited.deinit();
    const opts = inherited.value.object;
    try t.expect(!opts.contains("thinking") and !opts.contains("output_config"));
    try t.expect(!opts.contains("tools") and !opts.get("stream").?.bool);
    req.messages = history_with_calls[0..1];
    try t.expectError(error.InvalidInput, request.encode(a, req, false));
    req.messages = &.{ history_with_calls[1], history_with_calls[0] };
    try t.expectError(error.InvalidInput, request.encode(a, req, false));
}

test "native search needs a supported protocol and capability, never a shadowing local tool" {
    const cancel: api.CancelToken = .{};
    var req = multimodalRequest(&cancel, .openai_chat);
    req.web_search = true;
    try t.expectError(error.UnsupportedCapability, request.encode(a, req, false));
    req.target.protocol = .openai_responses;
    req.target.web_search = false;
    try t.expectError(error.UnsupportedCapability, request.encode(a, req, false));
    req.target.web_search = true;
    req.tools = &.{.{ .name = "web_search", .description = "local", .parameters = "{}" }};
    try t.expectError(error.InvalidInput, request.encode(a, req, false));
}

test "duplicate, unknown or interrupted tool results cannot close a batch" {
    const cancel: api.CancelToken = .{};
    var history = history_with_calls;
    var req = multimodalRequest(&cancel, .anthropic_messages);
    req.messages = &history;
    history[4] = history[3];
    try t.expectError(error.InvalidInput, request.encode(a, req, false));
    history[4] = .{ .tool = .{ .call_id = "unknown", .text = "" } };
    try t.expectError(error.InvalidInput, request.encode(a, req, false));
    history[4] = .{ .user = .{ .text = "next" } };
    try t.expectError(error.InvalidInput, request.encode(a, req, false));
}

test "Messages validates raw tool inputs as single objects before embedding them" {
    const cancel: api.CancelToken = .{};
    var req = multimodalRequest(&cancel, .anthropic_messages);
    for ([_][]const u8{ "[]", "{}{}", "{\"a\":1,\"a\":2}" }) |invalid| {
        req.messages = &.{
            history_with_calls[1],
            .{ .assistant = .{ .calls = &.{.{
                .id = "a",
                .name = "read",
                .arguments = invalid,
            }} } },
            history_with_calls[4],
        };
        try t.expectError(error.InvalidInput, request.encode(a, req, false));
    }
}
