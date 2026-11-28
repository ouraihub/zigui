//! The frame loop seen from a view: clicks, keyboard focus, rebuilds, widget state by id.
const std = @import("std");
const ui = @import("zigui_ui");
const snapshot = @import("snapshot.zig");
const base = @import("zigui_base");
const testing = std.testing;

const Counter = struct {
    n: i64 = 0,
    dark: bool = false,
    builds: u32 = 0,

    fn view(s: *Counter, c: *ui.Context) void {
        s.builds += 1;
        const col = ui.div(c).column().sizeFull().center().gap(12).bg(c.theme.background);
        defer col.end();
        ui.textf(c, .{ .size = 24, .weight = .bold }, "{d}", .{s.n});
        const row = ui.div(c).row().gap(8);
        defer row.end();
        if (ui.button(c, "Decrement", .{}).clicked) s.n -= 1;
        if (ui.button(c, "Increment", .{ .variant = .primary }).clicked) s.n += 1;
        _ = ui.checkbox(c, "Dark", &s.dark);
    }
};

fn tester() !ui.Tester {
    return ui.Tester.init(testing.allocator, .{ .size = .{ .w = 320, .h = 160 } });
}

test "a click changes state and the same frame already shows it" {
    var t = try tester();
    defer t.deinit();
    var s: Counter = .{};
    t.frame(ui.View.init(&s, Counter.view));
    try t.expectText("0");
    try t.click("Increment");
    try testing.expectEqual(@as(i64, 1), s.n);
    // The click's frame was built again before drawing: "1", not "0", is on screen.
    try t.expectText("1");
    try t.click("Decrement");
    try t.click("Decrement");
    try testing.expectEqual(@as(i64, -1), s.n);
}

test "a rebuild does not handle the same click twice" {
    var t = try tester();
    defer t.deinit();
    var s: Counter = .{};
    t.frame(ui.View.init(&s, Counter.view));
    const before = s.builds;
    try t.click("Increment");
    try testing.expectEqual(@as(i64, 1), s.n);
    // Press frame: one build. Release frame: the click, then one rebuild.
    try testing.expectEqual(before + 3, s.builds);
}

test "pressing on one button and releasing on another clicks neither" {
    var t = try tester();
    defer t.deinit();
    var s: Counter = .{};
    t.frame(ui.View.init(&s, Counter.view));
    const inc = (try t.find("Increment")).center();
    const dec = (try t.find("Decrement")).center();
    const in = &t.ctx.input;
    in.pointer = inc;
    in.pointer_down = true;
    in.pressed = true;
    t.frame(t.view.?);
    in.pointer = dec;
    in.pointer_down = false;
    in.released = true;
    t.frame(t.view.?);
    try testing.expectEqual(@as(i64, 0), s.n);
}

test "Tab moves focus through controls in order and Enter activates the focused one" {
    var t = try tester();
    defer t.deinit();
    var s: Counter = .{};
    t.frame(ui.View.init(&s, Counter.view));
    t.key(.tab, .{}); // Decrement
    t.key(.tab, .{}); // Increment
    t.key(.enter, .{});
    try testing.expectEqual(@as(i64, 1), s.n);
    t.key(.tab, .{}); // Dark
    t.key(.space, .{});
    try testing.expect(s.dark);
    t.key(.tab, .{ .shift = true }); // back to Increment
    t.key(.space, .{});
    try testing.expectEqual(@as(i64, 2), s.n);
}

test "boxes keep their ids when an unkeyed sibling before them comes and goes" {
    const S = struct {
        banner: bool = false,

        fn view(s: *@This(), c: *ui.Context) void {
            const col = ui.div(c).column();
            defer col.end();
            if (s.banner) ui.text(c, "banner", .{});
            _ = ui.button(c, "Keyed", .{});
        }
    };
    var t = try tester();
    defer t.deinit();
    var s: S = .{};
    t.frame(ui.View.init(&s, S.view));
    const before = try t.node("Keyed");
    s.banner = true;
    t.frame(t.view.?);
    const after = try t.node("Keyed");
    try testing.expectEqual(before.id, after.id);
    // And the button moved down by the banner's line, as a real relayout would.
    try testing.expect(after.rect.y > before.rect.y);
}

test "two boxes with the same key are reported by path and logged without the key" {
    const S = struct {
        fn view(_: *const u8, c: *ui.Context) void {
            const row = ui.div(c).row();
            defer row.end();
            c.key("dup");
            ui.div(c).end();
            c.key("dup");
            ui.div(c).end();
        }
    };
    var t = try tester();
    defer t.deinit();
    var mem = base.MemorySink.init(testing.allocator, testing.io);
    defer mem.deinit();
    t.ctx.log = .init(mem.sink(), .{ .now_ms = zeroMs }, .debug);
    const z: u8 = 0;
    t.frame(ui.View.init(&z, S.view));
    try testing.expectEqual(@as(u32, 1), t.ctx.duplicates);
    const pair = t.ctx.first_duplicate.?;
    var a: [64]u8 = undefined;
    var b: [64]u8 = undefined;
    try testing.expectEqualStrings("/0/k:dup", t.ctx.pathOf(pair[0], &a));
    try testing.expectEqualStrings("/0/k:dup", t.ctx.pathOf(pair[1], &b));
    try testing.expectEqual(@as(usize, 1), mem.lines.items.len);
    try testing.expectEqualStrings(
        \\{"ts":0,"level":"warn","event":"ui.context.duplicate_id","depth":2}
    , mem.lines.items[0]);
}

fn zeroMs(_: ?*anyopaque) i64 {
    return 0;
}

test "hovering a button changes its fill" {
    var t = try tester();
    defer t.deinit();
    var s: Counter = .{};
    t.frame(ui.View.init(&s, Counter.view));
    const r = try t.find("Decrement");
    var before = try t.render(.white);
    defer before.deinit(testing.allocator);
    t.moveTo(r.center());
    var after = try t.render(.white);
    defer after.deinit(testing.allocator);
    const x: u32 = @intFromFloat(r.x + 3);
    const y: u32 = @intFromFloat(r.y + r.h / 2);
    try testing.expect(before.at(x, y) != after.at(x, y));
}

test "snapshot: counter, light and dark at 2x" {
    var s: Counter = .{ .n = 42, .dark = true };
    {
        var t = try tester();
        defer t.deinit();
        t.frame(ui.View.init(&s, Counter.view));
        var pm = try t.render(.white);
        defer pm.deinit(testing.allocator);
        try snapshot.expect(pm, "counter_light");
    }
    {
        var t = try ui.Tester.init(testing.allocator, .{
            .size = .{ .w = 320, .h = 160 },
            .scale = 2,
            .theme = .dark,
        });
        defer t.deinit();
        t.frame(ui.View.init(&s, Counter.view));
        var pm = try t.render(.black);
        defer pm.deinit(testing.allocator);
        try snapshot.expect(pm, "counter_dark_2x");
    }
}
