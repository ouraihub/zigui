//! Test-only peer for the three Agent protocols. No model calls or tools.
const std = @import("std");
const proc = @import("zigui_proc");
const Wire = struct {
    input: *proc.JsonlReader,
    output: *std.Io.Writer,
    gpa: std.mem.Allocator,

    fn read(self: Wire) !std.json.Parsed(std.json.Value) {
        return std.json.parseFromSlice(std.json.Value, self.gpa, (try self.input.next()) orelse return error.EndOfStream, .{ .allocate = .alloc_always });
    }

    fn send(self: Wire, value: anytype) !void {
        try proc.writeJsonl(self.output, value);
        try self.output.flush();
    }

    fn command(self: Wire, key: []const u8, expected: []const u8) !std.json.Parsed(std.json.Value) {
        const parsed = try self.read();
        errdefer parsed.deinit();
        if (!equal(get(parsed.value, key), expected)) return error.WrongCommand;
        return parsed;
    }
};

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len > 1 and std.mem.eql(u8, args[1], "install")) {
        for ([_][]const u8{ "--ignore-scripts", "--save-exact", "@example/install-fixture@1.2.3" }) |expected| {
            for (args[2..]) |arg| {
                if (std.mem.eql(u8, arg, expected)) break;
            } else return error.WrongInstallArguments;
        }
        const dir = std.Io.Dir.cwd();
        try dir.createDirPath(init.io, "node_modules/@example/install-fixture");
        try dir.writeFile(init.io, .{ .sub_path = "node_modules/@example/install-fixture/package.json", .data = "{\"name\":\"@example/install-fixture\",\"version\":\"1.2.3\",\"bin\":{\"fixture\":\"entry.js\"}}" });
        try dir.writeFile(init.io, .{ .sub_path = "node_modules/@example/install-fixture/entry.js", .data = "fixture" });
        return std.Io.File.stdout().writeStreamingAll(init.io, "installed\n");
    }
    if (args.len < 3) return error.MissingMode;
    var in_buf: [16 * 1024 + 2]u8 = undefined;
    var input = std.Io.File.stdin().readerStreaming(init.io, &in_buf);
    var reader = try proc.JsonlReader.init(&input.interface, in_buf.len - 2);
    var out_buf: [4096]u8 = undefined;
    var output = std.Io.File.stdout().writerStreaming(init.io, &out_buf);
    const wire: Wire = .{ .input = &reader, .output = &output.interface, .gpa = init.gpa };
    if (std.mem.eql(u8, args[1], "--profile") and std.mem.eql(u8, args[2], "acp")) {
        if (args.len == 3) return dsh(wire, false);
        if (args.len != 5 or !std.mem.eql(u8, args[3], "--patch")) return error.WrongManagedModel;
        try checkDshPatch(init, args[4]);
        return dsh(wire, true);
    }
    if (!std.mem.eql(u8, args[1], "--mode")) return error.WrongMode;
    if (std.mem.eql(u8, args[2], "rpc")) {
        const managed = args.len == 7;
        if (managed and (!std.mem.eql(u8, args[3], "--extension") or !std.mem.eql(u8, args[5], "--model"))) return error.WrongManagedModel;
        return piOrOmp(wire, false, false, managed);
    }
    if (std.mem.eql(u8, args[2], "rpc-ui")) {
        if (args.len == 3) return piOrOmp(wire, true, false, false);
        if ((args.len != 5 and args.len != 7 and args.len != 9) or !std.mem.eql(u8, args[3], "--approval-mode")) return error.WrongMode;
        const managed = args.len == 9;
        const discovery = args.len == 7;
        if (!std.mem.eql(u8, args[4], if (managed) "write" else "always-ask")) return error.WrongApprovalMode;
        if (discovery and (!std.mem.eql(u8, args[5], "--no-ui") or !std.mem.eql(u8, args[6], "--no-session"))) return error.WrongCatalogFlags;
        if (managed and (!std.mem.eql(u8, args[5], "-e") or !std.mem.eql(u8, args[7], "--model") or !std.mem.eql(u8, args[8], "autocode-7/org/exact-model"))) return error.WrongManagedModel;
        return piOrOmp(wire, true, discovery, managed);
    }
    return error.WrongMode;
}

fn response(wire: Wire, cmd: std.json.Value, data: anytype) !void {
    try wire.send(.{ .type = "response", .id = get(cmd, "id"), .command = get(cmd, "type"), .success = true, .data = data });
}

fn delta(wire: Wire, text: []const u8) !void {
    try wire.send(.{ .type = "message_update", .assistantMessageEvent = .{ .type = "text_delta", .delta = text } });
}

fn piOrOmp(wire: Wire, omp: bool, discovery: bool, managed: bool) !void {
    if (omp) {
        try wire.send(.{ .type = "ready", .protocolVersion = 1, .supportedProtocolVersions = [_]u32{ 1, 2 } });
        const negotiate = try wire.command("type", "negotiate_protocol");
        defer negotiate.deinit();
        try response(wire, negotiate.value, .{ .protocolVersion = 2 });
        try wire.send(.{ .type = "session_settled" });
        if (discovery) {
            const catalog = try wire.command("type", "get_available_models");
            defer catalog.deinit();
            try response(wire, catalog.value, .{ .models = .{
                .{ .id = "org/exact-model", .provider = "fixture-native", .name = "Exact model", .reasoning = true, .thinking = .{ .efforts = .{ "minimal", "high", "max", "future" } } },
                .{ .id = "plain", .provider = "other", .reasoning = false },
                .{ .id = "invalid", .provider = "" },
            } });
            const extra = wire.read() catch |err| switch (err) {
                error.EndOfStream => return,
                else => return err,
            };
            extra.deinit();
            return error.UnexpectedCatalogCommand;
        }
        for ([_][]const u8{ "set_event_filter", "set_ask_dialog" }) |name| {
            const cmd = try wire.command("type", name);
            defer cmd.deinit();
            try response(wire, cmd.value, .{});
        }
    }
    var state = try wire.read();
    var selected = false;
    var mismatch = false;
    var effort_mismatch = false;
    if (omp and (managed or equal(get(state.value, "type"), "set_model"))) {
        if (!managed) {
            const model = state;
            defer model.deinit();
            mismatch = equal(get(model.value, "modelId"), "org/mismatch");
            if (!equal(get(model.value, "provider"), "fixture-native") or
                (!mismatch and !equal(get(model.value, "modelId"), "org/exact-model"))) return error.WrongModel;
            try response(wire, model.value, .{});
        }
        {
            const effort = if (managed) state else try wire.command("type", "set_thinking_level");
            defer effort.deinit();
            if (!equal(get(effort.value, "type"), "set_thinking_level")) return error.WrongCommand;
            effort_mismatch = equal(get(effort.value, "level"), "max");
            if (!effort_mismatch and !equal(get(effort.value, "level"), "high")) return error.WrongEffort;
            try response(wire, effort.value, .{});
        }
        selected = true;
        state = try wire.command("type", "get_state");
    }
    defer state.deinit();
    if (!equal(get(state.value, "type"), "get_state")) return error.WrongCommand;
    try response(wire, state.value, .{
        .model = .{
            .id = if (selected or managed) @as([]const u8, "org/exact-model") else "fixture",
            .provider = if (managed) @as([]const u8, "autocode-7") else if (selected) "fixture-native" else "fixture",
        },
        .thinkingLevel = if (selected) @as([]const u8, "high") else "off",
    });
    if (mismatch or effort_mismatch) {
        const unexpected = try wire.command("type", "prompt");
        defer unexpected.deinit();
        // If the worker ignores the mismatch, make the unexpected prompt succeed.
        try response(wire, unexpected.value, .{ .agentInvoked = false });
        return;
    }
    const cmd = try wire.command("type", "prompt");
    defer cmd.deinit();
    const expire_approval = omp and equal(get(cmd.value, "message"), "Expire the approval fixture");
    if (!expire_approval and !equal(get(cmd.value, "message"), "中文 🚀")) return error.WrongPrompt;
    try response(wire, cmd.value, .{});
    if (expire_approval) {
        try wire.send(.{
            .type = "extension_ui_request",
            .id = "expire-approval",
            .method = "select",
            .title = "Read notes",
            .approval = true,
            .options = .{ "Approve Once", "Deny" },
            .timeout = 500,
        });
        const unexpected = try wire.read();
        defer unexpected.deinit();
        return error.UnexpectedDecision;
    }
    if (omp) {
        try wire.send(.{ .type = "prompt_result", .id = "foreign", .status = "completed", .sessionSettled = true });
        try wire.send(.{ .type = "auto_retry_start", .attempt = 1, .maxAttempts = 3, .delayMs = 250, .errorMessage = "Overloaded: private upstream detail" });
        try wire.send(.{ .type = "auto_retry_end", .attempt = 1, .success = true });
    }
    try wire.send(.{ .type = "message_update", .assistantMessageEvent = .{ .type = "thinking_delta", .delta = "Public activity detail" } });
    try wire.send(.{ .type = "message_update", .assistantMessageEvent = .{ .type = "thinking_end" } });
    try wire.send(.{ .type = "tool_execution_start", .toolCallId = "tool-1", .toolName = "Read notes", .args = .{ .path = "fixture-preview.txt" } });
    try delta(wire, "# Summary\n\n");
    try wire.send(.{ .type = "extension_ui_request", .id = "permission", .method = "confirm", .title = "Read notes", .message = "Allow once?" });
    const decision = try wire.command("type", "extension_ui_response");
    defer decision.deinit();
    const confirmed = get(decision.value, "confirmed");
    if (!equal(get(decision.value, "id"), "permission") or confirmed != .bool or confirmed.bool) return error.WrongDecision;
    if (omp) {
        try selectAnswer(wire, .{
            .type = "extension_ui_request",
            .id = "permission-legacy",
            .method = "select",
            .title = "Read notes",
            .options = .{ "Deny", "Approve" },
        }, "Deny");
        try selectAnswer(wire, .{
            .type = "extension_ui_request",
            .id = "permission-new",
            .method = "select",
            .title = "Read notes",
            .message = "One-shot fixture",
            .approval = true,
            .options = .{ "Approve Always", "Approve Once", "Approve for Session", "Deny" },
        }, "Approve Once");
        try selectAnswer(wire, .{
            .type = "extension_ui_request",
            .id = "permission-always",
            .method = "select",
            .title = "Read notes",
            .approval = true,
            .options = .{ "Approve Always", "Deny" },
        }, null);
        try selectAnswer(wire, .{
            .type = "extension_ui_request",
            .id = "plain-select",
            .method = "select",
            .title = "Read notes",
            .options = .{ "Approve Once", "Deny" },
        }, null);
    }
    try wire.send(.{ .type = "tool_execution_end", .toolCallId = "tool-1", .isError = false, .result = .{ .content = .{ .{ .type = "text", .text = "Private tool preview" }, .{ .type = "image", .text = "Not display text" } } } });
    if (omp) {
        try wire.send(.{ .type = "prompt_result", .id = get(cmd.value, "id"), .status = "completed", .sessionSettled = false });
        const payload = "{\"type\":\"message_update\",\"assistantMessageEvent\":{\"type\":\"text_delta\",\"delta\":\"Denied.\"}}";
        const enc = std.base64.standard.Encoder;
        const slices = [2][]const u8{ payload[0..19], payload[19..] };
        for (slices, 0..) |slice, index| {
            var encoded: [128]u8 = undefined;
            try wire.send(.{ .type = "rpc_chunk", .chunkId = "fixture-2", .index = index, .count = 2, .byteLength = payload.len, .data = enc.encode(&encoded, slice) });
        }
        try wire.send(.{ .type = "session_settled" });
    } else {
        try delta(wire, "Denied.");
        try wire.send(.{ .type = "agent_settled", .aborted = false });
    }
}

fn selectAnswer(wire: Wire, request: anytype, expected: ?[]const u8) !void {
    try wire.send(request);
    const reply = try wire.command("type", "extension_ui_response");
    defer reply.deinit();
    if (!equal(get(reply.value, "id"), request.id)) return error.WrongDecision;
    if (expected) |value| {
        if (!equal(get(reply.value, "value"), value)) return error.WrongDecision;
    } else {
        const cancelled = get(reply.value, "cancelled");
        if (cancelled != .bool or !cancelled.bool) return error.WrongDecision;
    }
}

fn rpc(wire: Wire, id: std.json.Value, result: anytype) !void {
    try wire.send(.{ .jsonrpc = "2.0", .id = id, .result = result });
}

fn update(wire: Wire, value: anytype) !void {
    try wire.send(.{ .jsonrpc = "2.0", .method = "session/update", .params = .{ .sessionId = "acp-test", .update = value } });
}

fn checkDshPatch(init: std.process.Init, path: []const u8) !void {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, path, init.gpa, .limited(4096));
    defer init.gpa.free(bytes);
    const parsed = try std.json.parseFromSlice(std.json.Value, init.gpa, bytes, .{});
    defer parsed.deinit();
    if (parsed.value != .array or parsed.value.array.items.len != 2) return error.WrongPatch;
    const llm, const acp = parsed.value.array.items[0..2].*;
    const provider = get(get(get(llm, "config"), "providers"), "autocode-7");
    const models = get(provider, "models");
    const route = get(acp, "config");
    if (!equal(get(llm, "id"), "llm-pi-ai") or !equal(get(acp, "id"), "acp") or
        !equal(get(route, "provider"), "autocode-7") or !equal(get(route, "model"), "org/exact-model") or
        models != .array or models.array.items.len != 1 or !equal(get(models.array.items[0], "id"), "org/exact-model") or
        !equal(get(provider, "baseURL"), "http://127.0.0.1:8080/v1") or !equal(get(provider, "api"), "openai-completions"))
        return error.WrongManagedModel;
    const key = "AUTOCODE_MANAGED_API_KEY";
    if (!equal(get(provider, "apiKeyEnv"), key) or std.mem.find(u8, bytes, "test-key") != null or
        !std.mem.eql(u8, init.environ_map.get(key) orelse return error.MissingKey, "test-key")) return error.WrongKey;
}

fn dsh(wire: Wire, managed: bool) !void {
    const init = try wire.command("method", "initialize");
    defer init.deinit();
    try rpc(wire, get(init.value, "id"), .{ .protocolVersion = 1 });
    const new = try wire.command("method", "session/new");
    defer new.deinit();
    const params = get(new.value, "params");
    if (get(params, "mcpServers") != .object or get(params, "cwd") != .string) return error.WrongSession;
    try rpc(wire, get(new.value, "id"), .{ .sessionId = "acp-test" });
    const prompt = try wire.command("method", "session/prompt");
    defer prompt.deinit();
    const prompt_parts = get(get(prompt.value, "params"), "prompt");
    if (prompt_parts != .array or prompt_parts.array.items.len != 1 or
        !equal(get(prompt_parts.array.items[0], "text"), "中文 🚀")) return error.WrongPrompt;
    try wire.send(.{ .jsonrpc = "2.0", .id = "reverse", .method = "fs/write_text_file", .params = .{} });
    const unsupported = try wire.command("id", "reverse");
    defer unsupported.deinit();
    const code = get(get(unsupported.value, "error"), "code");
    if (code != .integer or code.integer != -32601) return error.ReverseMethodAccepted;
    try update(wire, .{ .sessionUpdate = "agent_thought_chunk", .content = .{ .type = "text", .text = "Public activity detail" } });
    try update(wire, .{ .sessionUpdate = "tool_call", .toolCallId = "tool-1", .title = "Read notes", .status = "pending", .rawInput = .{ .path = "fixture-preview.txt" } });
    try update(wire, .{ .sessionUpdate = "agent_message_chunk", .content = .{ .type = "text", .text = "# Summary\n\n" } });
    if (managed) try dshPermission(wire, "permission-once", "Read notes: One-shot fixture", "once");
    try dshPermission(wire, "permission", "Read notes", "deny");
    try update(wire, .{ .sessionUpdate = "tool_call_update", .toolCallId = "tool-1", .status = "completed", .rawOutput = "Private tool preview" });
    try update(wire, .{ .sessionUpdate = "agent_message_chunk", .content = .{ .type = "text", .text = "Denied." } });
    try rpc(wire, get(prompt.value, "id"), .{ .stopReason = "end_turn" });
}

fn dshPermission(wire: Wire, id: []const u8, title: []const u8, expected: []const u8) !void {
    const Option = struct { kind: []const u8, optionId: []const u8, name: []const u8 };
    try wire.send(.{ .jsonrpc = "2.0", .id = id, .method = "session/request_permission", .params = .{
        .sessionId = "acp-test",
        .toolCall = .{ .toolCallId = "tool-1", .title = title },
        .options = [_]Option{ .{ .kind = "allow_always", .optionId = "always", .name = "Always" }, .{ .kind = "allow_once", .optionId = "once", .name = "Once" }, .{ .kind = "reject_once", .optionId = "deny", .name = "Deny" } },
    } });
    const reply = try wire.command("id", id);
    defer reply.deinit();
    const decision = get(get(reply.value, "result"), "outcome");
    if (!equal(get(decision, "outcome"), "selected") or !equal(get(decision, "optionId"), expected)) return error.WrongDecision;
}

fn get(value: std.json.Value, key: []const u8) std.json.Value {
    return if (value == .object) value.object.get(key) orelse .null else .null;
}

fn equal(value: std.json.Value, expected: []const u8) bool {
    return value == .string and std.mem.eql(u8, value.string, expected);
}
