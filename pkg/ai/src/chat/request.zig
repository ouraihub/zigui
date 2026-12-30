//! Convert an approved API root and typed history to a single provider POST.
const std = @import("std");
const api = @import("../types.zig");
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

/// Returns an owned operation URL, rejecting unsafe or already operation-specific roots.
pub fn endpoint(a: Allocator, base: []const u8, protocol: api.Protocol) api.Error![]u8 {
    if (base.len == 0 or base.len > 4096) return error.InvalidEndpoint;
    for (base) |c| if (c <= ' ' or c >= 0x7f or c == '\\') return error.InvalidEndpoint;
    const uri = std.Uri.parse(base) catch return error.InvalidEndpoint;
    if (uri.user != null or uri.password != null or uri.query != null or uri.fragment != null or
        uri.port == 0) return error.InvalidEndpoint;
    const host = (uri.host orelse return error.InvalidEndpoint).percent_encoded;
    std.Io.net.HostName.validate(host) catch return error.InvalidEndpoint;
    const plain = std.ascii.eqlIgnoreCase(uri.scheme, "http");
    if (!plain and !std.ascii.eqlIgnoreCase(uri.scheme, "https")) return error.InvalidEndpoint;
    const local = std.ascii.eqlIgnoreCase(host, "localhost");
    if (plain and !local) {
        const ip = std.Io.net.Ip4Address.parse(host, 0) catch return error.InvalidEndpoint;
        if (ip.bytes[0] != 127) return error.InvalidEndpoint;
    }
    const path = std.mem.trimEnd(u8, uri.path.percent_encoded, "/");
    for ([_][]const u8{ "/models", "/chat/completions", "/responses", "/messages" }) |operation| {
        if (std.ascii.endsWithIgnoreCase(path, operation)) return error.InvalidEndpoint;
    }
    const root = std.mem.trimEnd(u8, base, "/");
    const version: []const u8 = if (path.len == 0) "/v1" else "";
    const suffix: []const u8 = switch (protocol) {
        .openai_chat => "/chat/completions",
        .openai_responses => "/responses",
        .anthropic_messages => "/messages",
    };
    if (plain and local) {
        // Never resolve a plaintext name through DNS or the machine's hosts file.
        const tail = root["http://".len + host.len ..];
        return std.mem.concat(a, u8, &.{ "http://127.0.0.1", tail, version, suffix });
    }
    return std.mem.concat(a, u8, &.{ root, version, suffix });
}

fn account(remaining: *usize, bytes: []const u8) api.Error!void {
    if (bytes.len > remaining.*) return error.InputTooLarge;
    if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidInput;
    remaining.* -= bytes.len;
}

fn requireObject(a: Allocator, bytes: []const u8) api.Error!void {
    const doc = api.object(a, bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidInput,
    };
    doc.deinit();
}

fn validImage(image: api.Image) bool {
    const b = image.bytes;
    return switch (image.format) {
        .png => std.mem.startsWith(u8, b, "\x89PNG\r\n\x1a\n"),
        .jpeg => std.mem.startsWith(u8, b, "\xff\xd8\xff"),
        .webp => b.len >= 12 and eql(u8, b[0..4], "RIFF") and eql(u8, b[8..12], "WEBP"),
        .gif => std.mem.startsWith(u8, b, "GIF87a") or std.mem.startsWith(u8, b, "GIF89a"),
    };
}

fn validate(a: Allocator, req: api.Request, streaming: bool) api.Error!void {
    const target = req.target;
    if (!api.validId(target.model) or req.messages.len == 0 or req.max_output == 0)
        return error.InvalidInput;
    if (req.messages.len > 4096 or req.tools.len > 128) return error.InputTooLarge;
    if ((streaming and !target.streaming) or (req.effort != null and !target.reasoning) or
        (req.tools.len != 0 and !target.tools) or
        (req.web_search and (!target.web_search or target.protocol == .openai_chat)) or
        (target.protocol == .anthropic_messages and req.effort == .minimal))
        return error.UnsupportedCapability;
    if (target.key) |key| {
        if (key.len == 0 or key.len > 16384) return error.InvalidInput;
        for (key) |c| if (c <= ' ' or c >= 0x7f) return error.InvalidInput;
    }
    var remaining: usize = 1024 * 1024;
    var image_count: usize = 0;
    for (req.tools, 0..) |tool, i| {
        if (!api.validName(tool.name) or (req.web_search and eql(u8, tool.name, "web_search")))
            return error.InvalidInput;
        for (req.tools[0..i]) |prior| if (eql(u8, tool.name, prior.name)) return error.InvalidInput;
        try account(&remaining, tool.description);
        try account(&remaining, tool.parameters);
        try requireObject(a, tool.parameters);
    }
    var pending: [api.max_calls][]const u8 = undefined;
    var count: usize = 0;
    for (req.messages, 0..) |message, index| {
        if (count != 0 and message != .tool) return error.InvalidInput;
        switch (message) {
            .system => |s| {
                // Moving a later instruction to the top would change the history's meaning.
                if (target.protocol == .anthropic_messages and
                    (index != 0 or req.messages.len == 1)) return error.InvalidInput;
                try account(&remaining, s);
            },
            .user => |user| {
                try account(&remaining, user.text);
                if (user.images.len != 0 and !target.vision) return error.UnsupportedCapability;
                if (user.images.len > 4 - image_count) return error.InputTooLarge;
                image_count += user.images.len;
                for (user.images) |image| {
                    if (image.bytes.len > 4 * 1024 * 1024) return error.InputTooLarge;
                    if (!validImage(image)) return error.InvalidInput;
                }
            },
            .assistant => |reply| {
                try account(&remaining, reply.text);
                if (reply.calls.len != 0 and !target.tools) return error.UnsupportedCapability;
                if (reply.calls.len > pending.len) return error.InputTooLarge;
                var batch_remaining: usize = api.max_batch;
                for (reply.calls) |call| {
                    if (!api.validName(call.name) or !api.validId(call.id))
                        return error.InvalidInput;
                    if (call.arguments.len > api.max_arguments or
                        call.arguments.len > batch_remaining) return error.InputTooLarge;
                    batch_remaining -= call.arguments.len;
                    for (pending[0..count]) |id| {
                        if (eql(u8, id, call.id)) return error.InvalidInput;
                    }
                    try account(&remaining, call.arguments);
                    try requireObject(a, call.arguments);
                    pending[count] = call.id;
                    count += 1;
                }
            },
            .tool => |result| {
                for (pending[0..count], 0..) |id, i| {
                    if (!eql(u8, id, result.call_id)) continue;
                    count -= 1;
                    pending[i] = pending[count];
                    break;
                } else return error.InvalidInput;
                try account(&remaining, result.text);
            },
        }
    }
    if (count != 0) return error.InvalidInput;
}

const Json = std.json.Stringify;
const Schema = struct {
    bytes: []const u8,
    pub fn jsonStringify(self: Schema, writer: *Json) Json.Error!void {
        // The exact bytes have already been parsed as one JSON object.
        try writer.beginWriteRaw();
        try writer.writer.writeAll(self.bytes);
        writer.endWriteRaw();
    }
};

const Tools = struct {
    protocol: api.Protocol,
    items: []const api.Tool,
    web_search: bool,

    pub fn jsonStringify(self: Tools, writer: *Json) Json.Error!void {
        try writer.beginArray();
        for (self.items) |tool| {
            const schema: Schema = .{ .bytes = tool.parameters };
            switch (self.protocol) {
                .openai_chat => try writer.write(.{ .type = "function", .function = .{
                    .name = tool.name,
                    .description = tool.description,
                    .parameters = schema,
                } }),
                .openai_responses => try writer.write(.{
                    .type = "function",
                    .name = tool.name,
                    .description = tool.description,
                    .parameters = schema,
                    .strict = false,
                }),
                .anthropic_messages => try writer.write(.{
                    .name = tool.name,
                    .description = tool.description,
                    .input_schema = schema,
                }),
            }
        }
        if (self.web_search) switch (self.protocol) {
            .openai_chat => unreachable, // Rejected by validate.
            .openai_responses => try writer.write(.{ .type = "web_search" }),
            .anthropic_messages => try writer.write(.{
                .type = "web_search_20250305",
                .name = "web_search",
                .max_uses = 5,
            }),
        };
        try writer.endArray();
    }
};

const History = struct {
    protocol: api.Protocol,
    items: []const api.Message,

    pub fn jsonStringify(self: History, writer: *Json) Json.Error!void {
        try writer.beginArray();
        var i: usize = 0;
        while (i < self.items.len) {
            const message = self.items[i];
            i += 1;
            switch (message) {
                .system => |s| try writer.write(.{ .role = "system", .content = s }),
                .user => |user| {
                    if (user.images.len == 0) {
                        try writer.write(.{ .role = "user", .content = user.text });
                        continue;
                    }
                    try beginTurn(writer, "user");
                    const kind: []const u8 = if (self.protocol == .openai_responses)
                        "input_text"
                    else
                        "text";
                    if (user.text.len != 0) try writer.write(.{ .type = kind, .text = user.text });
                    for (user.images) |image| try writeImage(writer, self.protocol, image);
                    try writer.endArray();
                    try writer.endObject();
                },
                .assistant => |reply| {
                    if (reply.calls.len == 0) {
                        try writer.write(.{ .role = "assistant", .content = reply.text });
                    } else {
                        try writeCalls(writer, self.protocol, reply.text, reply.calls);
                    }
                },
                .tool => |result| switch (self.protocol) {
                    .openai_chat => try writer.write(.{
                        .role = "tool",
                        .tool_call_id = result.call_id,
                        .content = result.text,
                    }),
                    .openai_responses => try writer.write(.{
                        .type = "function_call_output",
                        .call_id = result.call_id,
                        .output = result.text,
                    }),
                    .anthropic_messages => {
                        // One user turn must answer every tool_use in the preceding turn.
                        const start = i - 1;
                        while (i < self.items.len and self.items[i] == .tool) i += 1;
                        try beginTurn(writer, "user");
                        for (self.items[start..i]) |item| try writer.write(.{
                            .type = "tool_result",
                            .tool_use_id = item.tool.call_id,
                            .content = item.tool.text,
                            .is_error = item.tool.is_error,
                        });
                        try writer.endArray();
                        try writer.endObject();
                    },
                },
            }
        }
        try writer.endArray();
    }
};

fn beginTurn(writer: *Json, role: []const u8) Json.Error!void {
    try writer.beginObject();
    try writer.objectField("role");
    try writer.write(role);
    try writer.objectField("content");
    try writer.beginArray();
}

fn writeCalls(
    writer: *Json,
    protocol: api.Protocol,
    text: []const u8,
    calls: []const api.Call,
) Json.Error!void {
    switch (protocol) {
        .openai_responses => {
            if (text.len != 0) try writer.write(.{ .role = "assistant", .content = text });
            for (calls) |call| try writer.write(.{
                .type = "function_call",
                .call_id = call.id,
                .name = call.name,
                .arguments = call.arguments,
            });
            return;
        },
        .openai_chat => {
            try writer.beginObject();
            try writer.objectField("role");
            try writer.write("assistant");
            if (text.len != 0) {
                try writer.objectField("content");
                try writer.write(text);
            }
            try writer.objectField("tool_calls");
            try writer.beginArray();
            for (calls) |call| try writer.write(.{
                .type = "function",
                .id = call.id,
                .function = .{ .name = call.name, .arguments = call.arguments },
            });
        },
        .anthropic_messages => {
            try beginTurn(writer, "assistant");
            if (text.len != 0) try writer.write(.{ .type = "text", .text = text });
            for (calls) |call| try writer.write(.{
                .type = "tool_use",
                .id = call.id,
                .name = call.name,
                .input = Schema{ .bytes = call.arguments },
            });
        },
    }
    try writer.endArray();
    try writer.endObject();
}

fn writeImage(writer: *Json, protocol: api.Protocol, image: api.Image) Json.Error!void {
    // The enum tag and base64 alphabet never require JSON escaping.
    try writer.beginWriteRaw();
    try writer.writer.writeAll(switch (protocol) {
        .openai_chat => "{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:image/",
        .openai_responses => "{\"type\":\"input_image\",\"image_url\":\"data:image/",
        .anthropic_messages => "{\"type\":\"image\",\"source\":{\"type\":\"base64\"," ++
            "\"media_type\":\"image/",
    });
    try writer.writer.writeAll(@tagName(image.format));
    const separator: []const u8 = if (protocol == .anthropic_messages)
        "\",\"data\":\""
    else
        ";base64,";
    try writer.writer.writeAll(separator);
    const codec = std.base64.standard.Encoder;
    const dst = try writer.writer.writableSlice(codec.calcSize(image.bytes.len));
    _ = codec.encode(dst, image.bytes);
    try writer.writer.writeAll(if (protocol == .openai_responses) "\"}" else "\"}}");
    writer.endWriteRaw();
}

/// Validates the full history and returns an owned body without endpoint credentials.
pub fn encode(a: Allocator, req: api.Request, streaming: bool) api.Error![]u8 {
    try validate(a, req, streaming);
    const protocol = req.target.protocol;
    const options: Json.Options = .{ .emit_null_optional_fields = false };
    const tools: ?Tools = if (req.tools.len != 0 or req.web_search) .{
        .protocol = protocol,
        .items = req.tools,
        .web_search = req.web_search,
    } else null;
    var history: History = .{ .protocol = protocol, .items = req.messages };
    return switch (protocol) {
        .openai_chat => Json.valueAlloc(a, .{
            .model = req.target.model,
            .messages = history,
            .tools = tools,
            .stream = streaming,
            .stream_options = if (streaming) .{ .include_usage = true } else null,
            .max_tokens = req.max_output,
            .reasoning_effort = req.effort,
        }, options),
        .openai_responses => Json.valueAlloc(a, .{
            .model = req.target.model,
            .input = history,
            .tools = tools,
            .stream = streaming,
            .max_output_tokens = req.max_output,
            .reasoning = if (req.effort) |level| .{ .effort = level } else null,
        }, options),
        .anthropic_messages => {
            const system: ?[]const u8 = if (history.items[0] == .system)
                history.items[0].system
            else
                null;
            if (system != null) history.items = history.items[1..];
            const thinking: []const u8 = if (req.effort == .none) "disabled" else "adaptive";
            return Json.valueAlloc(a, .{
                .model = req.target.model,
                .system = system,
                .messages = history,
                .tools = tools,
                .stream = streaming,
                .max_tokens = req.max_output orelse 4096,
                .thinking = if (req.effort != null) .{ .type = thinking } else null,
                .output_config = if (req.effort != null and req.effort != .none)
                    .{ .effort = req.effort.? }
                else
                    null,
            }, options);
        },
    };
}
