//! `ui.select` and `ui.badge` through the public API: keyboard, pointer, Escape inside a dialog.
const std = @import("std");
const ui = @import("zigui_ui");
const testing = std.testing;

const Fixture = struct {
    choice: ?usize = 1,
    dialog: bool = false,
    open: bool = true,

    fn view(f: *Fixture, c: *ui.Context) void {
        const choices = [_][]const u8{ "Red", "Green", "Blue" };
        if (f.dialog) {
            const d = ui.dialog(c, "Prefs", &f.open, .{ .w = 260, .h = 120 }) orelse return;
            defer d.end();
            f.pick(c, &choices);
        } else f.pick(c, &choices);
    }

    fn pick(f: *Fixture, c: *ui.Context, choices: []const []const u8) void {
        ui.badge(c, "Beta", .accent);
        const r = ui.select(c, "Color", choices, f.choice, .{ .width = 120 });
        if (r.picked) |i| f.choice = i;
        if (c.focus == 0) c.setFocus(r.id);
    }
};

test "sibling dropdowns have independent overlays and restore their own focus" {
    const Pair = struct {
        picks: [2]usize = .{ 0, 0 },

        fn draw(self: *@This(), c: *ui.Context) void {
            for ([_][]const u8{ "First", "Second" }, &self.picks) |label, *choice| {
                const result = ui.select(c, label, &.{ "A", "B" }, choice.*, .{});
                if (result.picked) |index| choice.* = index;
            }
        }
    };
    var pair: Pair = .{};
    var t = try ui.Tester.init(testing.allocator, .{});
    defer t.deinit();
    const view = ui.View.init(&pair, Pair.draw);
    t.frame(view);
    t.frame(view);
    try testing.expectEqual(@as(u32, 0), t.ctx.duplicates);
    try t.click("First");
    t.key(.down, .{});
    t.key(.enter, .{});
    try testing.expectEqual((try t.node("First")).id, t.ctx.focus);
    try testing.expectEqual([2]usize{ 1, 0 }, pair.picks);
    try t.click("Second");
    try t.click("B");
    try testing.expectEqual((try t.node("Second")).id, t.ctx.focus);
    try testing.expectEqual([2]usize{ 1, 1 }, pair.picks);
    try testing.expectEqual(@as(u32, 0), t.ctx.duplicates);
}

test "keyboard opens at the current value, moves, picks and returns focus" {
    var f: Fixture = .{};
    var t = try ui.Tester.init(testing.allocator, .{ .size = .{ .w = 300, .h = 240 } });
    defer t.deinit();
    const view = ui.View.init(&f, Fixture.view);
    t.frame(view);
    const trigger = (try t.node("Color")).id;
    try testing.expectEqual(trigger, t.ctx.focus);
    try testing.expect(!t.has("Blue"));
    t.key(.enter, .{});
    try testing.expectEqual((try t.node("Green")).id, t.ctx.focus);
    try testing.expect((try t.node("Green")).semantic.button.selected.?);
    t.key(.down, .{});
    try testing.expectEqual((try t.node("Blue")).id, t.ctx.focus);
    t.key(.down, .{});
    try testing.expectEqual((try t.node("Red")).id, t.ctx.focus);
    t.key(.enter, .{});
    try testing.expectEqual(@as(?usize, 0), f.choice);
    try testing.expect(!t.has("Blue"));
    try testing.expectEqual(trigger, t.ctx.focus);
    try testing.expect(!(try t.node("Beta")).interactive);
}

test "a click picks, and Escape closes only the list inside a dialog" {
    var f: Fixture = .{ .dialog = true };
    var t = try ui.Tester.init(testing.allocator, .{ .size = .{ .w = 300, .h = 240 } });
    defer t.deinit();
    const view = ui.View.init(&f, Fixture.view);
    t.frame(view);
    try t.click("Color");
    try t.click("Blue");
    try testing.expectEqual(@as(?usize, 2), f.choice);
    try t.click("Color");
    try testing.expect(t.has("Red"));
    t.key(.escape, .{});
    try testing.expect(f.open);
    try testing.expect(!t.has("Red"));
    try testing.expectEqual((try t.node("Color")).id, t.ctx.focus);
    t.key(.escape, .{});
    try testing.expect(!f.open);
}
