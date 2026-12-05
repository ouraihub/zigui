const std = @import("std");
const t = std.testing;
const options = @import("panic_log_options");

test "panic correlates the active trace and redacts its message without an ordinary logger" {
    try expectPanicRecord("active", "0123456789abcdef");
}

test "panic outside the operation does not report its previous trace" {
    try expectPanicRecord("restored", null);
}

fn expectPanicRecord(mode: []const u8, expected_trace: ?[]const u8) !void {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const peer = try std.Io.Dir.cwd().realPathFileAlloc(t.io, options.peer, t.allocator);
    defer t.allocator.free(peer);
    const result = try std.process.run(t.allocator, t.io, .{
        .argv = &.{ peer, mode },
        .cwd = .{ .dir = tmp.dir },
        .timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } },
    });
    defer t.allocator.free(result.stdout);
    defer t.allocator.free(result.stderr);
    try t.expectEqual(std.process.Child.Term{ .exited = 3 }, result.term);
    try t.expectEqualStrings("", result.stdout);
    try t.expectEqualStrings("", result.stderr);
    const data = try tmp.dir.readFileAlloc(t.io, "autocode.panic.jsonl", t.allocator, .limited(4096));
    defer t.allocator.free(data);
    try t.expect(std.mem.endsWith(u8, data, "\n"));
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, data, "\n"));
    try t.expect(std.mem.indexOf(u8, data, "fixture-secret") == null);
    try t.expect(std.mem.indexOf(u8, data, "workspace") == null);
    const parsed = try std.json.parseFromSlice(struct {
        ts: i64,
        level: []const u8,
        event: []const u8,
        code: []const u8,
        trace: ?[]const u8 = null,
    }, t.allocator, data, .{});
    defer parsed.deinit();
    try t.expectEqualStrings("err", parsed.value.level);
    try t.expectEqualStrings("app.panic.unhandled", parsed.value.event);
    try t.expectEqualStrings("E0012", parsed.value.code);
    if (expected_trace) |trace| {
        try t.expectEqualStrings(trace, parsed.value.trace orelse return error.MissingPanicTrace);
    } else {
        try t.expect(std.mem.indexOf(u8, data, "\"trace\"") == null);
    }
}
