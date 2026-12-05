const std = @import("std");
const ui = @import("zigui_ui");
const Page = @import("settings_page.zig").Page;

const trace_id = "abcdef0000000001";
const begin = "{\"ts\":1,\"level\":\"info\",\"event\":\"app.search.started\",\"trace\":\"" ++ trace_id ++ "\"}";
const done = "{\"ts\":3,\"level\":\"warn\",\"event\":\"app.search.failed\",\"trace\":\"" ++ trace_id ++ "\"}";
const panic = "{\"ts\":4,\"level\":\"err\",\"event\":\"app.panic.unhandled\",\"trace\":\"abcdef0000000002\"}";
const debug = "{\"ts\":2,\"level\":\"debug\",\"event\":\"app.search.step\"}";
const incomplete = "{\"ts\":7,\"level\":\"err\",\"event\":\"app.trailing.record\"}";

const Fixture = struct {
    page: Page = .{},
    reads: usize = 0,

    fn draw(self: *Fixture, c: *ui.Context) void {
        self.page.drawWindow(c, .en, .configured, "");
    }

    fn recent(ptr: *anyopaque, a: std.mem.Allocator) std.mem.Allocator.Error![]const []const u8 {
        const self: *Fixture = @ptrCast(@alignCast(ptr));
        self.reads += 1;
        return a.dupe([]const u8, &.{ done, debug, begin });
    }
};

test "log viewer settings search finds Logs and exposes keyboard filters and explicit copy" {
    const t = std.testing;
    var fixture: Fixture = .{};
    defer fixture.page.deinit();
    fixture.page.logs.source = .{ .io = t.io, .folder = null, .memory = &fixture, .recent = Fixture.recent };
    fixture.page.logs.refresh(t.allocator);
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 900, .h = 680 } });
    defer tester.deinit();
    tester.frame(ui.View.init(&fixture, Fixture.draw));
    try tester.click("Search settings…");
    tester.typeText("panic diagnostics");
    try tester.click("Logs");
    try t.expectEqual((try tester.node("Search logs")).id, tester.ctx.focus);
    try tester.expectText(begin);
    try tester.expectText(done);
    try tester.expectText(debug);
    try tester.click(begin);
    tester.key(.home, .{});
    try t.expectEqual((try tester.node(done)).id, tester.ctx.focus);
    try t.expectEqual(@as(?bool, true), (try tester.node(done)).semantic.button.selected);
    try tester.click("Search logs");
    try t.expect((try tester.node("Open log folder")).semantic.button.disabled);
    try t.expect(tester.clip.text == null);

    tester.typeText("SEARCH.FAILED");
    try tester.expectText(done);
    try t.expect(!tester.has(begin) and !tester.has(debug));
    tester.key(.a, .{ .ctrl = true });
    tester.typeText("no such event");
    try tester.expectText("No matching log records.");
    tester.key(.a, .{ .ctrl = true });
    tester.key(.backspace, .{});
    try tester.click("Issues only");
    try t.expect((try tester.node("Issues only")).semantic.checkbox);
    try tester.expectText(done);
    try t.expect(!tester.has(begin) and !tester.has(debug));

    try tester.click("Filter by trace ID");
    tester.typeText("ABCDEF0000000002");
    try t.expect((try tester.node("Copy line")).semantic.button.disabled);
    try tester.expectText("No matching log records.");
    tester.key(.a, .{ .ctrl = true });
    tester.typeText("ABCDEF0000000001");
    try tester.expectText(done);
    try tester.click(done);
    try t.expect(tester.clip.text == null);
    try tester.click("Copy line");
    try t.expectEqualStrings(done, tester.clip.text.?);
    try tester.click("Copy trace ID");
    try t.expectEqualStrings(trace_id, tester.clip.text.?);
    try tester.click("Copy trace records");
    try t.expectEqualStrings(begin ++ "\n" ++ done, tester.clip.text.?);
    try tester.expectText("All retained records for this trace were copied.");
    try t.expectEqual(@as(usize, 1), fixture.reads);
}

test "log viewer refresh reads disk without appending and excludes incomplete records" {
    const t = std.testing;
    var temp = t.tmpDir(.{});
    defer temp.cleanup();
    const filename = "autocode.panic.jsonl";
    try temp.dir.writeFile(t.io, .{ .sub_path = filename, .data = panic ++ "\n" ++ incomplete });
    var fixture: Fixture = .{};
    defer fixture.page.deinit();
    fixture.page.show(.developer);
    fixture.page.topic_index = 1;
    fixture.page.logs.source = .{ .io = t.io, .folder = temp.dir, .memory = &fixture, .recent = Fixture.recent };
    fixture.page.logs.refresh(t.allocator);
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 850, .h = 670 } });
    defer tester.deinit();
    const view = ui.View.init(&fixture, Fixture.draw);
    tester.frame(view);
    try tester.expectText(panic);
    try t.expect(!tester.has(incomplete));
    try tester.click("Issues only");
    try tester.expectText(panic);
    try tester.expectText(done);
    try t.expect(!tester.has(begin) and !tester.has(debug));
    try t.expectEqual(@as(usize, 4), fixture.page.logs.snapshot.?.rows.items.len);

    // A new complete record becomes visible on refresh; the EOF fragment still does not.
    const newer_panic = "{\"ts\":6,\"level\":\"err\",\"event\":\"app.panic.new\"}";
    const updated = panic ++ "\n" ++ newer_panic ++ "\n" ++ incomplete;
    try temp.dir.writeFile(t.io, .{ .sub_path = filename, .data = updated });
    try t.expect(!tester.has(newer_panic));
    try tester.click("Refresh");
    try t.expect(fixture.page.logs.refresh_requested);
    fixture.page.logs.refresh(t.allocator);
    tester.frame(view);
    try t.expectEqual(@as(usize, 2), fixture.reads);
    try t.expectEqual(@as(usize, 5), fixture.page.logs.snapshot.?.rows.items.len);
    try tester.expectText(panic);
    try tester.expectText(newer_panic);
    try t.expect(!tester.has(incomplete));
    const file = try temp.dir.openFile(t.io, filename, .{});
    defer file.close(t.io);
    var actual: [updated.len]u8 = undefined;
    try t.expectEqual(@as(u64, actual.len), try file.length(t.io));
    try t.expectEqual(actual.len, try file.readPositionalAll(t.io, &actual, 0));
    try t.expectEqualStrings(updated, &actual);
    try tester.click("Open log folder");
    try t.expect(fixture.page.logs.open_requested);
}
