//! Request ownership, supersession, and terminal scan records.
const std = @import("std");
const base = @import("zigui_base");
const Worker = @import("worker.zig").Worker;
const ScanOperation = @import("root.zig").ScanOperation;
const ScanJob = @import("worker_scan_request.zig").Job;
const native = @import("platform/windows/watcher.zig");
const events = native.events;

test "workspace worker scan requests own inputs and discard superseded finder results" {
    const t = std.testing;
    const io = t.io;
    var logs = base.MemorySink.init(t.allocator, io);
    defer logs.deinit();
    const logger = base.Logger.init(logs.sink(), base.log.ioClock(&io), .info);
    const ready = try events.create(true);
    defer events.close(ready);
    const Wake = struct {
        fn wake(_: *anyopaque) void {}
    };
    var worker: Worker = .{
        .allocator = t.allocator,
        .io = t.io,
        .waker = .{ .ptr = ready, .wakeFn = Wake.wake },
        .path = "private-root",
        .thread = undefined,
        .request_event = ready,
    };
    defer worker.pending.deinit(t.allocator);
    defer worker.scan_request.deinit(t.allocator);
    const canceled = ScanOperation.start(logger, &io, .finder);
    try worker.expandAll(canceled);
    var stale = worker.takeScanRequest();
    defer stale.deinit(t.allocator);

    const configure = ScanOperation.start(logger, &io, .configure);
    var pattern = "**/private-pattern.tmp".*;
    try worker.configure(.{ .exclusions = &.{&pattern}, .depth = 2 }, configure);
    @memset(&pattern, 'x');
    const expand = ScanOperation.start(logger, &io, .expand);
    var path = "private-dir".*;
    try worker.expand(&path, expand);
    @memset(&path, 'x');
    const superseded = ScanJob.take(&stale.finder).?;
    worker.publishFinder(superseded.result(.{ .allocator = t.allocator, .entries = &.{} }, .scan));
    try t.expect(worker.pending.finder == null);

    const failed = ScanOperation.start(logger, &io, .finder);
    try worker.expandAll(failed);
    var current = worker.takeScanRequest();
    defer current.deinit(t.allocator);
    try t.expectEqualStrings("**/private-pattern.tmp", current.policy.?.value.exclusions[0]);
    try t.expect(current.paths.contains("private-dir"));
    const finder = ScanJob.take(&current.finder).?;
    worker.publishFinder(finder.result(error.EntryLimitExceeded, .scan));
    try t.expectError(error.EntryLimitExceeded, worker.pending.finder.?.value);
    worker.cancelFinder(.canceled); // Failure stays failed even when later discarded.

    const tree = ScanJob.take(&current.tree).?;
    worker.publicationChannel().publish(.{
        .tree = tree.result(.{ .allocator = t.allocator, .entries = &.{} }, .scan),
    });
    var update = worker.take();
    defer update.deinit(t.allocator);
    var snapshot = try update.tree.?.accept();
    update.tree = null;
    defer snapshot.deinit();

    const closed = ScanOperation.start(logger, &io, .finder);
    try worker.expandAll(closed);
    worker.cancelFinder(.canceled);

    const expected = [_]struct {
        trace: base.TraceId,
        outcome: []const u8,
        reason: []const u8 = "",
        warnings: usize = 0,
    }{
        .{ .trace = canceled.span.trace, .outcome = "canceled", .reason = "superseded" },
        .{ .trace = configure.span.trace, .outcome = "canceled", .reason = "superseded" },
        .{ .trace = expand.span.trace, .outcome = "ok" },
        .{ .trace = failed.span.trace, .outcome = "failed", .warnings = 1 },
        .{ .trace = closed.span.trace, .outcome = "canceled", .reason = "canceled" },
    };
    for (expected, 0..) |item, i| {
        try t.expect(item.trace != .none);
        for (expected[0..i]) |previous| try t.expect(item.trace != previous.trace);
        var trace_buf: [32]u8 = undefined;
        const trace = try std.fmt.bufPrint(
            &trace_buf,
            "\"trace\":\"{x:0>16}\"",
            .{@backingInt(item.trace)},
        );
        var outcome_buf: [32]u8 = undefined;
        const outcome = try std.fmt.bufPrint(&outcome_buf, "\"outcome\":\"{s}\"", .{item.outcome});
        var terminal: usize = 0;
        var warnings: usize = 0;
        for (logs.lines.items) |line| {
            try t.expect(std.mem.indexOf(u8, line, "private-") == null);
            if (std.mem.indexOf(u8, line, trace) == null) continue;
            if (std.mem.indexOf(u8, line, "\"event\":\"app.workspace.scan_failed\"") != null)
                warnings += 1;
            if (std.mem.indexOf(u8, line, "\"event\":\"app.workspace.scan_finished\"") == null)
                continue;
            try t.expect(std.mem.indexOf(u8, line, outcome) != null);
            try t.expect(std.mem.indexOf(u8, line, "\"elapsed_ms\":") != null);
            if (std.mem.eql(u8, item.outcome, "ok"))
                try t.expect(std.mem.indexOf(u8, line, "\"level\":\"info\"") != null);
            if (item.reason.len != 0) {
                var reason_buf: [32]u8 = undefined;
                const reason = try std.fmt.bufPrint(
                    &reason_buf,
                    "\"reason\":\"{s}\"",
                    .{item.reason},
                );
                try t.expect(std.mem.indexOf(u8, line, reason) != null);
            }
            terminal += 1;
        }
        try t.expectEqual(@as(usize, 1), terminal);
        try t.expectEqual(item.warnings, warnings);
    }
    // Starts, terminals, and one failure diagnostic.
    try t.expectEqual(2 * expected.len + 1, logs.lines.items.len);
}
