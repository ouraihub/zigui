const std = @import("std");
const ui = @import("zigui_ui");
const Page = @import("../settings/settings_page.zig").Page;
const Row = Page.LogViewer.Row;
const trace_id = "abcdef0000000001";
const begin = "[1970-01-01T00:00:00.001Z INF] TraceId:" ++ trace_id ++ "|app.search.started";
const done = "[1970-01-01T00:00:00.003Z WRN] TraceId:" ++ trace_id ++ "|app.search.failed|outcome=failed|elapsed_ms=67|code=E0009";
const panic = "{\"ts\":4,\"level\":\"err\",\"event\":\"app.panic.unhandled\",\"trace\":\"1234567800000002\"}";
const debug = "[1970-01-01T00:00:00.002Z DBG] ui.search.step";
const incomplete = "{\"ts\":7,\"level\":\"err\",\"event\":\"app.trailing.record\"}";

const Fixture = struct {
    page: Page = .{},
    reads: usize = 0,

    fn draw(self: *Fixture, c: *ui.Context) void {
        self.page.drawWindow(c, .en, .configured, "");
    }

    fn recent(ptr: *anyopaque, a: std.mem.Allocator) std.mem.Allocator.Error![]const Row {
        const self: *Fixture = @ptrCast(@alignCast(ptr));
        self.reads += 1;
        return a.dupe(Row, &.{
            .{ .raw = done, .order_time = 3, .ts = 3, .level = .warn, .event = "app.search.failed", .trace = 0xabcdef0000000001, .layer = "app", .outcome = .failed, .elapsed_ms = 67, .code = .storage },
            .{ .raw = debug, .order_time = 2, .ts = 2, .level = .debug, .event = "ui.search.step", .layer = "ui" },
            .{ .raw = begin, .order_time = 1, .ts = 1, .level = .info, .event = "app.search.started", .trace = 0xabcdef0000000001, .layer = "app" },
        });
    }

    fn localSeconds(ts: i64) ?u32 {
        return switch (ts) {
            3 => 23 * 3600 + 59 * 60 + 59,
            1 => 0,
            else => null,
        };
    }
};

test "log viewer shows preferences when hidden and exposes structured rows when enabled" {
    const t = std.testing;
    var fixture: Fixture = .{};
    defer fixture.page.deinit();
    fixture.page.logs.source = .{ .io = t.io, .folder = null, .memory = &fixture, .recent = Fixture.recent, .local_seconds = Fixture.localSeconds };
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 900, .h = 680 } });
    defer tester.deinit();
    const view = ui.View.init(&fixture, Fixture.draw);
    tester.frame(view);
    try tester.click("Search settings…");
    tester.typeText("panic diagnostics");
    try tester.click("Logs");
    try t.expect(!tester.has("Search logs"));
    fixture.page.logs.refresh(t.allocator);
    try t.expectEqual(@as(usize, 0), fixture.reads);
    try tester.click("Show background logs");
    try t.expect(fixture.page.logs.requested.?.log_visible);
    fixture.page.logs.visible = true;
    fixture.page.logs.refresh(t.allocator);
    tester.frame(view);
    try tester.expectText("app.search.started");
    try tester.expectText("app.search.failed");
    try tester.expectText("Failed 67 ms · E0009");
    try tester.expectText("23:59:59");
    try tester.expectText("00:00:00");
    try t.expect(!tester.has("ui.search.step"));
    try t.expectEqual(@as(u32, 0), tester.ctx.duplicates);
    fixture.page.logs.level = .debug;
    tester.frame(view);
    try tester.expectText("ui.search.step");
    try t.expect(!tester.has(begin));
    try tester.click("Filter by event");
    try tester.click("Failed");
    try tester.expectText("app.search.failed");
    try t.expect(!tester.has("app.search.started") and !tester.has("ui.search.step"));
    try tester.click("Filter by module");
    try tester.click("ui");
    try tester.expectText("No matching logs.");
    try tester.click("Filter by event");
    try tester.click("All events");
    try tester.expectText("ui.search.step");
    try t.expect(!tester.has("app.search.failed"));
    try tester.click("Filter by module");
    try tester.click("All modules");

    try tester.click("Search logs");
    tester.typeText("SEARCH.FAILED");
    try tester.expectText("app.search.failed");
    try t.expect(!tester.has("app.search.started"));
    try tester.click("Copy current logs");
    try t.expectEqualStrings(done ++ "\n", tester.clip.text orelse return error.CopyCurrentLogsDidNotActivate);
    try tester.click("Search logs");
    tester.key(.a, .{ .ctrl = true });
    tester.typeText("no such event");
    try tester.expectText("No matching logs.");
    tester.key(.a, .{ .ctrl = true });
    tester.key(.backspace, .{});
    try tester.click("Issues only");
    try tester.expectText("app.search.failed");
    try t.expect(!tester.has("app.search.started") and !tester.has("ui.search.step"));
    try tester.click("Issues only");
    try tester.click("Filter trace abcdef00 · app.search.failed");
    try t.expect(!tester.has("ui.search.step"));
    try tester.click("Copy diagnostic ID");
    try t.expectEqualStrings(trace_id, tester.clip.text orelse return error.TraceCopyDidNotActivate);
    try tester.click("Search logs");
    tester.typeText("no trace match");
    try tester.expectText("No matching logs.");
    try tester.click("Clear trace abcdef00 ×");
    try t.expect(fixture.page.logs.trace == null);
    try tester.click("Search logs");
    tester.key(.a, .{ .ctrl = true });
    tester.key(.backspace, .{});
    try tester.click("Filter trace abcdef00 · app.search.failed");
    try tester.click("Filter trace abcdef00 · app.search.failed");
    try tester.expectText("ui.search.step");
    fixture.page.logs.level = .info;
    tester.frame(view);
    try t.expect(!tester.has("Debug"));
    try tester.click("Log level");
    try t.expect((try tester.node("Info")).semantic.button.selected.?);
    tester.key(.escape, .{});
    for ([_][]const u8{ "Debug", "Warning", "Error", "Info" }, [_]@TypeOf(fixture.page.logs.level){ .debug, .warn, .err, .info }) |name, value| {
        try tester.click("Log level");
        try tester.click(name);
        try t.expectEqual(value, fixture.page.logs.requested.?.log_level);
        fixture.page.logs.level = value;
        fixture.page.logs.requested = null;
        tester.frame(view);
        try t.expectEqual(value == .debug, tester.has("ui.search.step"));
        try t.expectEqual(value == .debug or value == .info, tester.has("app.search.started"));
        try t.expectEqual(value != .err, tester.has("app.search.failed"));
        if (value == .err) {
            try tester.expectText("Showing 0 records · Local time · refreshes every 2 s");
            try t.expect((try tester.node("Copy current logs")).semantic.button.disabled);
        }
        if (value == .warn) {
            try tester.click("Copy current logs");
            try t.expectEqualStrings(done ++ "\n", tester.clip.text.?);
        }
        try tester.click("Log level");
        try t.expect((try tester.node(name)).semantic.button.selected.?);
        tester.key(.escape, .{});
    }
    fixture.page.logs.level_pinned = true;
    tester.frame(view);
    try t.expect((try tester.node("Log level")).semantic.button.disabled);
    tester.ctx.size = .{ .w = 480, .h = 680 };
    tester.frame(view);
    const refresh = try tester.find("Refresh");
    const folder = try tester.find("Open log folder");
    try t.expect(refresh.w >= 50 and folder.x + folder.w <= tester.ctx.size.w);
    try tester.click("Refresh");
    try t.expect(fixture.page.logs.refresh_requested);
}

test "log viewer refresh reads disk without appending and preserves filters" {
    const t = std.testing;
    var temp = t.tmpDir(.{});
    defer temp.cleanup();
    const filename = "autocode.panic.jsonl";
    try temp.dir.writeFile(t.io, .{ .sub_path = filename, .data = panic ++ "\n" ++ incomplete });
    const history = "[1970-01-01T00:00:00.005Z ERR] TraceId:1234567800000002|app.search.timeout|outcome=timeout|elapsed_ms=125|code=E0002";
    try temp.dir.writeFile(t.io, .{ .sub_path = "autocode.1970-01-01.trace.log", .data = history ++ "\n" ++ done ++ "\n" });
    var fixture: Fixture = .{};
    defer fixture.page.deinit();
    fixture.page.showLogs();
    fixture.page.logs.visible = true;
    fixture.page.logs.source = .{ .io = t.io, .folder = temp.dir, .memory = &fixture, .recent = Fixture.recent, .local_seconds = Fixture.localSeconds };
    fixture.page.logs.refresh(t.allocator);
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 850, .h = 670 } });
    defer tester.deinit();
    const view = ui.View.init(&fixture, Fixture.draw);
    tester.frame(view);
    try tester.expectText("app.panic.unhandled");
    try tester.expectText("app.search.timeout");
    try tester.expectText("Timed out 125 ms · E0002");
    try t.expectEqual(@as(usize, 5), fixture.page.logs.snapshot.?.rows.items.len);
    try t.expect(!tester.has("app.trailing.record"));
    try tester.click("Issues only");

    const newer_panic = "{\"ts\":6,\"level\":\"err\",\"event\":\"app.panic.new\"}";
    const updated = panic ++ "\n" ++ newer_panic ++ "\n" ++ incomplete;
    try temp.dir.writeFile(t.io, .{ .sub_path = filename, .data = updated });
    try tester.click("Refresh");
    try t.expect(fixture.page.logs.refresh_requested);
    fixture.page.logs.refresh(t.allocator);
    tester.frame(view);
    try tester.expectText("app.panic.new");
    try t.expect(!tester.has("app.search.started") and !tester.has("app.trailing.record"));
    const actual = try temp.dir.readFileAlloc(t.io, filename, t.allocator, .limited(4096));
    defer t.allocator.free(actual);
    try t.expectEqualStrings(updated, actual);
    try tester.click("Open log folder");
    try t.expect(fixture.page.logs.open_requested);
}
