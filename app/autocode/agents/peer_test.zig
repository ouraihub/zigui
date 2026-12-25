//! Exercises the real job/pipe/controller lifecycle against a deterministic protocol peer.
const std = @import("std");
const testing = std.testing;
const base = @import("zigui_base");
const events = @import("autocode_agent_events");
const Turn = @import("execution/turn.zig").Turn;
const io = testing.io;
const gpa = testing.allocator;

const Wake = struct {
    event: std.Io.Event = .unset,
    fn wake(ptr: *anyopaque) void {
        const self: *Wake = @ptrCast(@alignCast(ptr));
        self.event.set(io);
    }
};

test "Pi OMP and DSH stream Markdown and round-trip a denied request over real pipes" {
    var seen: [3]base.TraceId = undefined;
    for ([_]events.Backend{ .pi, .omp, .dsh }, 0..) |backend, i| {
        seen[i] = try runPeerWithSelection(backend, false, null, null, false);
        try testing.expect(std.mem.findScalar(base.TraceId, seen[0..i], seen[i]) == null);
    }
}

test "stopping a blocked permission expires the request and reaps the process" {
    _ = try runPeerWithSelection(.omp, true, null, null, false);
}

test "OMP applies exact native model and effort before the prompt" {
    _ = try runPeerWithSelection(.omp, false, .{ .id = "org/exact-model", .provider = "fixture-native" }, .high, false);
}

test "OMP does not prompt when selected model readback differs" {
    _ = try runPeerWithSelection(.omp, false, .{ .id = "org/mismatch", .provider = "fixture-native" }, .high, true);
}

test "OMP does not prompt when requested effort is clamped" {
    _ = try runPeerWithSelection(.omp, false, .{ .id = "org/exact-model", .provider = "fixture-native" }, .max, true);
}

test "managed OMP projects the selected model, then checks its effective route" {
    _ = try runPeerWithSelection(.omp, false, .{ .id = "org/exact-model" }, .high, false);
}

test "OMP discovery publishes catalog and advertises only supported efforts" {
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    const exe = try std.Io.Dir.cwd().realPathFileAlloc(io, @import("agent_test_options").peer, gpa);
    defer gpa.free(exe);
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("OMP_EXECUTABLE", exe);
    var cwd_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const cwd = cwd_buf[0..try temp.dir.realPath(io, &cwd_buf)];
    var wake: Wake = .{};
    const worker = try Turn.discover(gpa, io, .{ .ptr = &wake, .wakeFn = Wake.wake }, &env, cwd, null);
    defer worker.deinit();
    try wake.event.waitTimeout(io, .{ .deadline = .fromNow(io, .{ .clock = .awake, .raw = .fromSeconds(10) }) });
    const rows = switch (worker.catalog()) {
        .ready => |rows| rows,
        else => return error.ExpectedCatalog,
    };
    try testing.expectEqual(@as(usize, 2), rows.len);
    try testing.expectEqualStrings("org/exact-model", rows[0].id);
    try testing.expectEqualStrings("fixture-native", rows[0].provider);
    try testing.expectEqualStrings("Exact model", rows[0].label);
    try testing.expectEqual(@as(u8, 0b1010011), rows[0].efforts);
    try testing.expectEqualStrings("plain", rows[1].label);
    try testing.expectEqual(@as(u8, 0), rows[1].efforts);
    var queue: [Turn.capacity]events.Event = undefined;
    const batch = worker.take(&queue);
    defer for (queue[0..batch.len]) |event| Turn.release(gpa, event);
    try testing.expectEqual(@as(usize, 0), batch.len);
    try testing.expectEqual(events.Outcome.completed, batch.result.?.outcome);
}

test "managed launch files select the route protocol without embedding credentials" {
    const provider = @import("autocode_provider");
    const managed = @import("execution/managed.zig");
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    const key = "synthetic-launch-key";
    const sealed = try provider.seal(gpa, key);
    defer gpa.free(sealed);
    var parent: std.process.Environ.Map = .init(gpa);
    defer parent.deinit();
    try parent.put("OPENAI_API_KEY", "unrelated");
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    for ([_]events.Backend{ .pi, .omp, .dsh }) |backend| {
        for ([_]struct { protocol: @import("autocode_model_services_contract").Protocol, wire: []const u8, url: []const u8 }{
            .{ .protocol = .openai_chat, .wire = "openai-completions", .url = "http://127.0.0.1:8080/v1" },
            .{ .protocol = .openai_responses, .wire = "openai-responses", .url = "http://127.0.0.1:8080/v1" },
            .{ .protocol = .anthropic_messages, .wire = "anthropic-messages", .url = "http://127.0.0.1:8080" },
        }) |item| {
            var projection = try managed.Launch.init(arena.allocator(), io, &parent, backend, .{
                .dir = temp.dir,
                .id = 7,
                .name = "Test provider",
                .url = "http://localhost:8080/v1",
                .model = "chat/test",
                .key = sealed,
                .protocol = item.protocol,
                .reasoning = true,
                .efforts = 0b0010010,
            });
            const filename = projection.filename;
            {
                defer projection.deinit(io);
                const bytes = try temp.dir.readFileAlloc(io, filename, gpa, .limited(4096));
                defer gpa.free(bytes);
                const expected_api = try std.fmt.allocPrint(arena.allocator(), "\"api\":\"{s}\"", .{item.wire});
                const expected_url = try std.fmt.allocPrint(arena.allocator(), "\"{s}\"", .{item.url});
                try testing.expect(std.mem.find(u8, bytes, expected_api) != null);
                try testing.expect(std.mem.find(u8, bytes, expected_url) != null);
                try testing.expect(std.mem.find(u8, bytes, "\"reasoning\":true") != null);
                try testing.expect(std.mem.find(u8, bytes, "\"thinking\":{\"mode\":\"effort\",\"efforts\":[\"minimal\",\"high\"]}") != null);
                try testing.expect(std.mem.find(u8, bytes, key) == null);
                try testing.expectEqualStrings(key, projection.env.get("AUTOCODE_MANAGED_API_KEY").?);
                try testing.expect(projection.env.get("OPENAI_API_KEY") == null);
            }
            try testing.expectError(error.FileNotFound, temp.dir.statFile(io, filename, .{}));
        }
    }
}

test "isolated manager process stages an install that can be located and removed" {
    const packages = @import("zigui_package_install");
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const exe = try std.Io.Dir.cwd().realPathFileAlloc(io, @import("agent_test_options").peer, a);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    const spec: packages.Spec = .{ .id = "fixture", .package = "@example/install-fixture", .version = "1.2.3", .bin = "fixture" };
    try packages.managed.install(a, io, temp.dir, spec, .npm, .{ .exe = exe }, &env);
    const installed = (try packages.managed.locate(a, io, temp.dir, spec)) orelse return error.PackageNotPublished;
    try testing.expectEqualStrings("entry.js", std.fs.path.basename(installed));
    const plan = try packages.managed.prepare(a, io, temp.dir, spec);
    try packages.managed.remove(a, io, temp.dir, spec, plan);
    try testing.expect((try packages.managed.locate(a, io, temp.dir, spec)) == null);
}

fn runPeerWithSelection(backend: events.Backend, stop: bool, model: ?events.ModelChoice, effort: ?events.Effort, mismatch: bool) !base.TraceId {
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    const exe = try std.Io.Dir.cwd().realPathFileAlloc(io, @import("agent_test_options").peer, gpa);
    defer gpa.free(exe);
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    const name: []const u8 = switch (backend) {
        .pi => "PI_EXECUTABLE",
        .omp => "OMP_EXECUTABLE",
        .dsh => "DSH_EXECUTABLE",
    };
    try env.put(name, exe);
    var cwd_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const cwd = cwd_buf[0..try temp.dir.realPath(io, &cwd_buf)];
    const managed = if (model) |choice| choice.provider == null else false;
    const key = if (managed) try @import("autocode_provider").seal(gpa, "test-key") else null;
    defer if (key) |secret| gpa.free(secret);
    const source: ?@import("execution/managed.zig").Selection = if (key) |secret| .{
        .dir = temp.dir,
        .id = 7,
        .name = "Managed fixture",
        .url = "http://localhost:8080/v1",
        .model = model.?.id,
        .key = secret,
        .reasoning = true,
    } else null;
    var wake: Wake = .{};
    var logs = base.MemorySink.init(gpa, io);
    defer logs.deinit();
    const logger: base.Logger = .{ .sink = logs.sink(), .min_level = .debug };
    var seed: [8]u8 = undefined;
    io.random(&seed);
    var random = std.Random.DefaultPrng.init(@bitCast(seed));
    const trace = base.TraceId.generate(random.random());
    const clock_io = io;
    const span = base.log.Span.start(logger, base.log.ioMonotonicClock(&clock_io), trace);
    span.event(.debug, "app.agent.turn.started", .{ .backend = backend });
    const worker = try Turn.startWithSource(gpa, io, .{ .ptr = &wake, .wakeFn = Wake.wake }, &env, backend, cwd, (try temp.dir.stat(io)).inode, "中文 🚀", source, null, model, effort, span);
    var disposed = false;
    defer if (!disposed) worker.deinit();
    const deadline: std.Io.Timeout = .{ .deadline = .fromNow(io, .{ .clock = .awake, .raw = .fromSeconds(10) }) };
    var collected: std.Io.Writer.Allocating = .init(gpa);
    defer collected.deinit();
    var saw_thought = false;
    var tool_id: ?u64 = null;
    var tool_finished = false;
    var permission: ?u64 = null;
    while (true) {
        try wake.event.waitTimeout(io, deadline);
        wake.event.reset();
        var queue: [Turn.capacity]events.Event = undefined;
        const batch = worker.take(&queue);
        defer for (queue[0..batch.len]) |event| Turn.release(gpa, event);
        try testing.expectEqual(trace, batch.trace);
        for (queue[0..batch.len]) |event| switch (event) {
            .text_delta => |delta| try collected.writer.writeAll(delta),
            .thought_delta => |delta| {
                try testing.expectEqualStrings("Public activity detail", delta);
                saw_thought = true;
            },
            .tool_started => |tool| {
                try testing.expectEqualStrings("Read notes", tool.label);
                tool_id = tool.id;
            },
            .tool_finished => |tool| {
                try testing.expectEqual(tool_id.?, tool.id);
                try testing.expect(!tool.failed);
                tool_finished = true;
            },
            .permission_requested => |item| {
                try testing.expect(std.mem.indexOf(u8, item.summary, "Read notes") != null);
                try testing.expect(!worker.reply(item.id + 1, .allow_once));
                permission = item.id;
                if (stop) {
                    worker.stop();
                    try testing.expect(!worker.reply(item.id, .allow_once));
                } else {
                    try testing.expect(worker.reply(item.id, .deny));
                }
            },
            else => {},
        };
        if (batch.result) |terminal| {
            if (!stop) worker.finish(terminal.outcome);
            worker.deinit(); // Cancel is finalized here; a delivered terminal must not repeat.
            disposed = true;
            var trace_buf: [40]u8 = undefined;
            const trace_json = try std.fmt.bufPrint(&trace_buf, "\"trace\":\"{x:0>16}\"", .{@backingInt(trace)});
            var terminals: usize = 0;
            var diagnostics: usize = 0;
            for (logs.lines.items) |line| {
                try testing.expect(std.mem.find(u8, line, trace_json) != null);
                for ([_][]const u8{ "中文", "Read notes", "Public activity detail", "org/mismatch", "test-key", "localhost" }) |secret| {
                    try testing.expect(std.mem.find(u8, line, secret) == null);
                }
                if (std.mem.find(u8, line, "app.agent.turn.worker_failed") != null) diagnostics += 1;
                if (std.mem.find(u8, line, "app.agent.turn.finished") == null) continue;
                terminals += 1;
                try testing.expect(std.mem.find(u8, line, "\"elapsed_ms\":") != null);
                const expected = if (mismatch) "\"outcome\":\"failed\"" else if (stop) "\"outcome\":\"canceled\"" else "\"outcome\":\"ok\"";
                try testing.expect(std.mem.find(u8, line, expected) != null);
                if (!mismatch) try testing.expect(std.mem.find(u8, line, "\"level\":\"info\"") != null);
            }
            try testing.expectEqual(@as(usize, 1), terminals);
            try testing.expectEqual(@as(usize, @intFromBool(mismatch)), diagnostics);
            try testing.expectEqual(mismatch, terminal.selection_failed);
            if (mismatch) {
                try testing.expectEqual(events.Outcome.failed, terminal.outcome);
                try testing.expect(permission == null);
                try testing.expectEqual(@as(usize, 0), collected.written().len);
                return trace;
            }
            try testing.expect(permission != null);
            try testing.expect(saw_thought);
            try testing.expectEqual(if (stop) events.Outcome.canceled else .completed, terminal.outcome);
            try testing.expectEqualStrings(if (stop) "# Summary\n\n" else "# Summary\n\nDenied.", collected.written());
            try testing.expectEqual(!stop, tool_finished);
            return trace;
        }
    }
}
