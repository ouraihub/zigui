//! Creates explicit operation spans at workbench use-case boundaries.
const std = @import("std");
const base = @import("zigui_base");

pub fn start(logger: base.Logger, io: *const std.Io, comptime event: []const u8) base.log.Span {
    const span = create(logger, io);
    span.event(.info, event, .{});
    return span;
}

pub fn create(logger: base.Logger, io: *const std.Io) base.log.Span {
    var id: u64 = 0;
    io.random(std.mem.asBytes(&id));
    var random = std.Random.DefaultPrng.init(id);
    return base.log.Span.start(logger, base.log.ioMonotonicClock(io), base.TraceId.generate(random.random()));
}

pub fn failure(err: anyerror, fallback: base.Code) base.log.Outcome {
    return .{ .failure = switch (err) {
        error.OutOfMemory => .out_of_memory,
        error.Canceled => .canceled,
        error.Timeout, error.TimedOut => .timeout,
        error.Conflict, error.SettingsChanged => .conflict,
        error.FileNotFound => .not_found,
        error.InvalidLocation, error.InvalidPath => .invalid_input,
        error.AccessDenied, error.RestrictedWorkspace => .unauthorized,
        else => fallback,
    } };
}

/// Assert the concrete operation results, distinct trace IDs and redaction in isolated fixtures.
pub fn expectTerminals(sink: *base.MemorySink, event: []const u8, expected: []const []const u8, private: []const u8) !void {
    const t = std.testing;
    sink.mutex.lockUncancelable(sink.io);
    defer sink.mutex.unlock(sink.io);
    var seen: std.AutoHashMap(u64, void) = .init(t.allocator);
    defer seen.deinit();
    var i: usize = 0;
    for (sink.lines.items) |line| {
        try t.expect(std.mem.find(u8, line, private) == null);
        const wire = try std.json.parseFromSlice(struct { event: []const u8, trace: ?[]const u8 = null, outcome: ?[]const u8 = null }, t.allocator, line, .{ .ignore_unknown_fields = true });
        defer wire.deinit();
        if (!std.mem.eql(u8, wire.value.event, event)) continue;
        try t.expect(i < expected.len);
        try t.expectEqualStrings(expected[i], wire.value.outcome orelse return error.MissingOutcome);
        const id = try std.fmt.parseInt(u64, wire.value.trace orelse return error.MissingTrace, 16);
        try t.expect(id != 0 and !(try seen.getOrPut(id)).found_existing);
        i += 1;
    }
    try t.expectEqual(expected.len, i);
}
