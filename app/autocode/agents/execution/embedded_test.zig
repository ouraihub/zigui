//! Real Turn worker, isolated workspace and sealed synthetic provider on numeric loopback.
const std = @import("std");
const t = std.testing;
const io = t.io;
const a = t.allocator;
const events = @import("autocode_agent_events");
const Turn = @import("turn.zig").Turn;
const Mode = enum { deny, allow, conflict, stop, private, escape, no_workspace };
const Wake = struct {
    ready: std.Io.Event = .unset,
    fn wake(ptr: *anyopaque) void {
        const self: *Wake = @ptrCast(@alignCast(ptr));
        self.ready.set(io);
    }
};

const Peer = struct {
    mode: Mode,
    requests: usize = 0,

    fn serve(self: *Peer, listener: *std.Io.net.Server) !void {
        while (true) {
            const conn = try listener.accept(io);
            defer conn.close(io);
            var input: [8192]u8 = undefined;
            var output: [4096]u8 = undefined;
            var reader = conn.reader(io, &input);
            var writer = conn.writer(io, &output);
            var server = std.http.Server.init(&reader.interface, &writer.interface);
            var req = try server.receiveHead();
            try t.expectEqual(.POST, req.head.method);
            try t.expectEqualStrings("/v1/chat/completions", req.head.target);
            var buf: [8192]u8 = undefined;
            const n = req.head.content_length orelse return error.MissingLength;
            if (n > buf.len) return error.TooLarge;
            try req.readerExpectNone(&.{}).readSliceAll(buf[0..@intCast(n)]);
            const doc = try std.json.parseFromSlice(std.json.Value, a, buf[0..@intCast(n)], .{});
            defer doc.deinit();
            const body = doc.value.object;
            try t.expectEqualStrings("local-model", body.get("model").?.string);
            const history = body.get("messages").?.array.items;
            const step = self.requests;
            self.requests += 1;
            if (self.mode == .no_workspace) {
                try t.expect(body.get("tools") == null);
            } else {
                const tools = body.get("tools").?.array.items;
                try t.expectEqual(2, tools.len);
                try t.expectEqualStrings("read_file", tools[0].object.get("function").?.object.get("name").?.string);
                try t.expectEqualStrings("replace_text", tools[1].object.get("function").?.object.get("name").?.string);
            }
            if (step > 0) {
                const result = history[history.len - 1].object;
                try t.expectEqualStrings("tool", result.get("role").?.string);
                try t.expectEqualStrings(if (step == 1) "r" else "w", result.get("tool_call_id").?.string);
                const value = result.get("content").?.string;
                if (step == 1) {
                    try t.expectEqualStrings(if (self.mode == .escape or self.mode == .private)
                        "outside resource scope"
                    else
                        "original note", value);
                } else switch (self.mode) {
                    .deny => try t.expectEqualStrings("approval denied", value),
                    .allow => try t.expectEqualStrings("Saved", value),
                    .conflict => try t.expect(std.mem.startsWith(u8, value, "Not saved")),
                    else => return error.UnexpectedContinuation,
                }
            }
            const done = self.mode == .no_workspace or step == 2 or
                (step == 1 and (self.mode == .escape or self.mode == .private));
            if (done) {
                try req.respond(
                    \\{"choices":[{"message":{"content":"Analysis finished"},"finish_reason":"stop"}]}
                , .{ .keep_alive = false });
                return;
            }
            const path = switch (self.mode) {
                .escape => "../notes.txt",
                .private => "private.txt",
                else => "notes.txt",
            };
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            const mem = arena.allocator();
            const args = if (step == 0)
                try std.json.Stringify.valueAlloc(mem, .{ .path = path }, .{})
            else
                try std.json.Stringify.valueAlloc(mem, .{ .path = path, .before = "original", .after = "edited" }, .{});
            const call = .{
                .id = if (step == 0) @as([]const u8, "r") else "w",
                .function = .{
                    .name = if (step == 0) @as([]const u8, "read_file") else "replace_text",
                    .arguments = args,
                },
            };
            const reply = try std.json.Stringify.valueAlloc(mem, .{ .choices = .{.{
                .message = .{ .tool_calls = .{call} },
                .finish_reason = "tool_calls",
            }} }, .{});
            try req.respond(reply, .{ .keep_alive = false });
            if (self.mode == .stop) return;
        }
    }
};

fn exercise(mode: Mode) !void {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "notes.txt", .data = "original note" });
    try tmp.dir.writeFile(io, .{ .sub_path = "private.txt", .data = "must stay local" });
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const cwd = buf[0..try tmp.dir.realPath(io, &buf)];
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    const url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{server.socket.address.getPort()});
    defer a.free(url);
    var peer: Peer = .{ .mode = mode };
    var future = try io.concurrent(Peer.serve, .{ &peer, &server });
    var joined = false;
    defer if (!joined) future.cancel(io) catch {};
    const key = try @import("zigui_model_provider").seal(a, "synthetic-only");
    defer a.free(key);
    var wake: Wake = .{};
    const inode = if (mode == .no_workspace) null else (try tmp.dir.stat(io)).inode;
    const worker = try Turn.startWithSource(a, io, .{ .ptr = &wake, .wakeFn = Wake.wake }, &env, .embedded, cwd, inode, "Analyze notes.txt", .{
        .dir = tmp.dir,
        .id = 1,
        .name = "Test",
        .url = url,
        .model = "local-model",
        .key = key,
        .tools = true,
        .private_files = &.{"private.txt"},
    }, null, .{ .id = "local-model" }, null, .ask, null);
    defer worker.deinit();
    const limit: std.Io.Timeout = .{ .deadline = .fromNow(io, .{ .clock = .awake, .raw = .fromSeconds(8) }) };
    var approvals: usize = 0;
    var finished: usize = 0;
    var started: usize = 0;
    var answered = false;
    while (true) {
        try wake.ready.waitTimeout(io, limit);
        wake.ready.reset();
        var queue: [Turn.capacity]events.Event = undefined;
        const batch = worker.take(&queue);
        defer for (queue[0..batch.len]) |e| Turn.release(a, e);
        for (queue[0..batch.len]) |event| switch (event) {
            .tool_started => |tool| {
                started += 1;
                try t.expectEqual(started, tool.id);
                try t.expectEqualStrings(if (started == 1) "read_file" else "replace_text", tool.label);
            },
            .permission_requested => |item| {
                approvals += 1;
                try t.expectEqual(started, approvals);
                try t.expect(std.mem.find(u8, item.summary, "notes.txt") != null);
                if (mode == .stop) {
                    worker.stop();
                } else {
                    if (mode == .conflict and approvals == 2)
                        try tmp.dir.writeFile(io, .{ .sub_path = "notes.txt", .data = "external" });
                    const deny = mode == .deny and approvals == 2;
                    try t.expect(worker.reply(item.id, if (deny) .deny else .allow_once));
                }
                try t.expect(!worker.reply(item.id, .allow_once));
            },
            .tool_finished => |tool| {
                finished += 1;
                try t.expectEqual(finished, tool.id);
                try t.expectEqual(finished == 2 and mode != .allow, tool.failed);
            },
            .text_completed => |text| {
                try t.expectEqualStrings("Analysis finished", text);
                answered = true;
            },
            else => {},
        };
        if (batch.result) |terminal| {
            try t.expectEqual(if (mode == .stop) events.Outcome.canceled else .completed, terminal.outcome);
            break;
        }
    }
    joined = true;
    try future.await(io);
    const expected: usize = switch (mode) {
        .stop => 1,
        .private, .escape, .no_workspace => 0,
        else => 2,
    };
    try t.expectEqual(expected, approvals);
    try t.expectEqual(if (mode == .stop) @as(usize, 0) else expected, finished);
    try t.expectEqual(mode != .stop, answered);
    const bytes = try tmp.dir.readFileAlloc(io, "notes.txt", a, .limited(128));
    defer a.free(bytes);
    try t.expectEqualStrings(switch (mode) {
        .allow => "edited note",
        .conflict => "external",
        else => "original note",
    }, bytes);
}

test "embedded reads once and refusal leaves the workspace unchanged" {
    try exercise(.deny);
}

test "embedded stops a waiting approval and rejects late decisions" {
    try exercise(.stop);
}

test "embedded approved exact edit refuses a stale version" {
    try exercise(.allow);
    try exercise(.conflict);
}

test "embedded blocks private and escaping paths and offers no tools outside workspaces" {
    try exercise(.private);
    try exercise(.escape);
    try exercise(.no_workspace);
}
