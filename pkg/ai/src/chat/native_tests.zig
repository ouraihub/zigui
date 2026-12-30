//! Feed complete documents or one byte per SSE chunk, then inspect owned results.
const std = @import("std");
const api = @import("../types.zig");
const Decoder = @import("response.zig").Decoder;
const t = std.testing;

fn ignore(_: *anyopaque, _: []const u8) bool {
    return true;
}

fn parse(protocol: api.Protocol, bytes: []const u8, streaming: bool) !api.Response {
    const token: api.CancelToken = .{};
    var unused: u8 = 0;
    const sink: api.EventSink = .{ .ptr = &unused, .on_text = ignore };
    var d = Decoder.init(t.allocator, t.io, &token, &token, if (streaming) sink else null);
    defer d.deinit();
    d.protocol = protocol;
    if (streaming) {
        for (bytes, 0..) |_, i| try d.feed(bytes[i..][0..1]);
    } else try d.feed(bytes);
    return d.finish();
}

fn frame(comptime json: []const u8) []const u8 {
    return "data: " ++ json ++ "\r\n\r\n";
}

const added = frame(
    \\{"type":"response.output_item.added","output_index":1,"item":{"type":"function_call","id":"fc1","call_id":"call1","name":"read","arguments":""}}
);
const delta = frame(
    \\{"type":"response.function_call_arguments.delta","output_index":1,"item_id":"fc1","delta":"{\"page\":2}"}
);
const complete = frame(
    \\{"type":"response.completed","response":{"status":"completed","output":[{"type":"reasoning"},{"type":"function_call","id":"fc1","call_id":"call1","name":"read","arguments":"{\"page\":2}"}],"usage":{"input_tokens":12,"input_tokens_details":{"cached_tokens":5}}}}
);

test "Responses commits the call ID, not the item ID, once and after completion only" {
    var r = try parse(.openai_responses, added ++ delta ++ complete, true);
    defer r.deinit();
    try t.expectEqual(.tool_calls, r.finish);
    try t.expectEqual(1, r.calls.len);
    try t.expectEqualStrings("call1", r.calls[0].id);
    try t.expectEqualStrings("{\"page\":2}", r.calls[0].arguments);
    try t.expectEqual(12, r.usage.input.?);
    try t.expectEqual(5, r.usage.cache_read.?);
    try t.expectError(error.IncompleteResponse, parse(.openai_responses, added ++ delta, true));
    const wrong = comptime frame(
        \\{"type":"response.function_call_arguments.delta","output_index":1,"item_id":"fc2","delta":"{}"}
    );
    try t.expectError(error.InvalidResponse, parse(.openai_responses, added ++ wrong ++ complete, true));
    const drift = comptime frame(
        \\{"type":"response.function_call_arguments.delta","output_index":1,"item_id":"fc1","delta":"{}"}
    );
    try t.expectError(error.InvalidResponse, parse(.openai_responses, added ++ drift ++ complete, true));
    const failed = comptime frame("{\"type\":\"response.failed\"}");
    try t.expectError(error.InvalidResponse, parse(.openai_responses, complete ++ failed, true));
    try t.expectError(error.ProviderFailed, parse(.openai_responses, added ++ failed, true));
}

test "Responses de-duplicates search sources and does not repeat a streamed final message" {
    const trace = comptime frame(
        \\{"type":"response.output_text.delta","delta":"引用"}
    ) ++ frame(
        \\{"type":"response.output_text.annotation.added","annotation":{"type":"url_citation","url":"https://a.invalid"}}
    ) ++ frame(
        \\{"type":"response.completed","response":{"status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"引用","annotations":[{"type":"url_citation","url":"https://a.invalid","title":"来源"}]}]},{"type":"web_search_call","action":{"sources":[{"type":"url","url":"file:///private"},{"type":"url","url":"https://b.invalid"}]}}]}}
    );
    var r = try parse(.openai_responses, trace, true);
    defer r.deinit();
    try t.expectEqualStrings("引用", r.text);
    try t.expectEqual(2, r.citations.len);
    try t.expectEqualStrings("来源", r.citations[0].title);
    try t.expectEqualStrings("https://b.invalid", r.citations[1].url);
    try t.expectEqual(0, r.calls.len);
    try t.expectError(error.IncompleteResponse, parse(.openai_responses,
        \\{"status":"completed","output":[{"type":"message","content":[{"type":"refusal"}]}]}
    , false));
    try t.expectError(error.IncompleteResponse, parse(.openai_responses,
        \\{"status":"incomplete","output":[]}
    , false));
}

const start = frame(
    \\{"type":"message_start","message":{"usage":{"input_tokens":7,"cache_read_input_tokens":2,"cache_creation_input_tokens":3}}}
);
const block = frame(
    \\{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"u1","name":"read","input":{}}}
);
const input = frame(
    \\{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{\"x\":1}"}}
);
const close = frame("{\"type\":\"content_block_stop\",\"index\":0}");
const reason = frame(
    \\{"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":0}}
);
const stop = frame("{\"type\":\"message_stop\"}");

test "Messages requires matching block, reason and stop, with cache totals counted once" {
    const prefix = comptime start ++ block ++ input;
    var r = try parse(.anthropic_messages, prefix ++ close ++ reason ++ stop, true);
    defer r.deinit();
    try t.expectEqualStrings("u1", r.calls[0].id);
    try t.expectEqualStrings("{\"x\":1}", r.calls[0].arguments);
    try t.expectEqual(12, r.usage.input.?);
    try t.expectEqual(0, r.usage.output.?);
    try t.expectEqual(3, r.usage.cache_write.?);
    for (comptime [_][]const u8{
        prefix ++ reason ++ stop,
        prefix ++ close ++ reason,
        prefix ++ close ++ stop,
        prefix ++ close ++ reason ++ "data: [DONE]\n\n",
    }) |wire| try t.expectError(error.IncompleteResponse, parse(.anthropic_messages, wire, true));
    const wrong = comptime frame("{\"type\":\"content_block_stop\",\"index\":1}");
    try t.expectError(error.InvalidResponse, parse(.anthropic_messages, prefix ++ wrong, true));
    try t.expectError(error.InvalidResponse, parse(.anthropic_messages,
        \\{"stop_reason":"end_turn","content":[],"usage":{"input_tokens":18446744073709551615,"cache_read_input_tokens":1}}
    , false));
}

test "Messages search evidence is passive and native input objects preserve integer tokens" {
    var r = try parse(.anthropic_messages,
        \\{"content":[{"type":"web_search_tool_result","content":[{"type":"web_search_result","url":"https://a.invalid"}]},
        \\{"type":"text","text":"正文","citations":[{"type":"web_search_result_location","url":"https://a.invalid","title":"标题"}]},
        \\{"type":"tool_use","id":"a","name":"read","input":{"n":18446744073709551615}},
        \\{"type":"tool_use","id":"b","name":"write","input":{}}],"stop_reason":"tool_use"}
    , false);
    defer r.deinit();
    try t.expectEqualStrings("正文", r.text);
    try t.expectEqual(1, r.citations.len);
    try t.expectEqualStrings("标题", r.citations[0].title);
    try t.expectEqual(2, r.calls.len);
    try t.expectEqualStrings("{\"n\":18446744073709551615}", r.calls[0].arguments);
    try t.expectEqualStrings("b", r.calls[1].id);
    try t.expectError(error.IncompleteResponse, parse(.anthropic_messages,
        \\{"stop_reason":"max_tokens","content":[{"type":"tool_use","name":"read","id":"a","input":{}}]}
    , false));
}
