//! More flexbox cases: padding, justify, align, stretch, min/max, fill, absolute, text.
const std = @import("std");
const ui = @import("zigui_ui");
const testing = std.testing;
const kit = @import("layout_kit.zig");

const layoutOf = kit.layoutOf;
const expectRect = kit.expectRect;
const box = kit.box;
const named = kit.named;

test "a row places children after its padding, gap between them" {
    var s = try layoutOf(100, 100, struct {
        fn f(c: *ui.Context) void {
            const r = ui.div(c).row().p(5).gap(4).wFull();
            defer r.end();
            box(c, "a", 10, 10);
            box(c, "b", 20, 10);
        }
    }.f);
    defer s.deinit();
    try expectRect(.{ .x = 5, .y = 5, .w = 10, .h = 10 }, try s.rect("a"));
    try expectRect(.{ .x = 19, .y = 5, .w = 20, .h = 10 }, try s.rect("b"));
}

test "justify center puts the free room on both sides" {
    var s = try layoutOf(100, 100, struct {
        fn f(c: *ui.Context) void {
            const r = ui.div(c).row().w(100).justifyCenter();
            defer r.end();
            box(c, "a", 20, 10);
            box(c, "b", 20, 10);
        }
    }.f);
    defer s.deinit();
    try expectRect(.{ .x = 30, .y = 0, .w = 20, .h = 10 }, try s.rect("a"));
    try expectRect(.{ .x = 50, .y = 0, .w = 20, .h = 10 }, try s.rect("b"));
}

test "justify end puts the free room first" {
    var s = try layoutOf(100, 100, struct {
        fn f(c: *ui.Context) void {
            const r = ui.div(c).row().w(100).justifyEnd();
            defer r.end();
            box(c, "a", 20, 10);
            box(c, "b", 30, 10);
        }
    }.f);
    defer s.deinit();
    try expectRect(.{ .x = 50, .y = 0, .w = 20, .h = 10 }, try s.rect("a"));
    try expectRect(.{ .x = 70, .y = 0, .w = 30, .h = 10 }, try s.rect("b"));
}

test "space between spreads three children to the edges" {
    var s = try layoutOf(100, 100, struct {
        fn f(c: *ui.Context) void {
            const r = ui.div(c).row().w(100).justifyBetween();
            defer r.end();
            box(c, "a", 10, 10);
            box(c, "b", 10, 10);
            box(c, "c", 10, 10);
        }
    }.f);
    defer s.deinit();
    try expectRect(.{ .x = 0, .y = 0, .w = 10, .h = 10 }, try s.rect("a"));
    try expectRect(.{ .x = 45, .y = 0, .w = 10, .h = 10 }, try s.rect("b"));
    try expectRect(.{ .x = 90, .y = 0, .w = 10, .h = 10 }, try s.rect("c"));
}

test "items center places children in the middle of the cross axis" {
    var s = try layoutOf(100, 100, struct {
        fn f(c: *ui.Context) void {
            const r = ui.div(c).row().w(100).h(40).itemsCenter();
            defer r.end();
            box(c, "a", 10, 10);
            box(c, "b", 10, 20);
        }
    }.f);
    defer s.deinit();
    try expectRect(.{ .x = 0, .y = 15, .w = 10, .h = 10 }, try s.rect("a"));
    try expectRect(.{ .x = 10, .y = 10, .w = 10, .h = 20 }, try s.rect("b"));
}

test "stretch gives an auto cross size the parent's inner size" {
    var s = try layoutOf(100, 100, struct {
        fn f(c: *ui.Context) void {
            const r = ui.div(c).row().w(100).h(40).p(5);
            defer r.end();
            named(c, ui.div(c).w(10), "s").end();
        }
    }.f);
    defer s.deinit();
    try expectRect(.{ .x = 5, .y = 5, .w = 10, .h = 30 }, try s.rect("s"));
}

test "items end in a column moves children to the right" {
    var s = try layoutOf(100, 100, struct {
        fn f(c: *ui.Context) void {
            const col = ui.div(c).column().w(100).itemsEnd();
            defer col.end();
            box(c, "a", 20, 10);
        }
    }.f);
    defer s.deinit();
    try expectRect(.{ .x = 80, .y = 0, .w = 20, .h = 10 }, try s.rect("a"));
}

test "nested padding adds up, and a box is as tall as its content and padding" {
    var s = try layoutOf(100, 100, struct {
        fn f(c: *ui.Context) void {
            const outer = ui.div(c).column().p(10).wFull();
            defer outer.end();
            const inner = named(c, ui.div(c).column().p(5).wFull(), "inner");
            defer inner.end();
            box(c, "a", 10, 10);
        }
    }.f);
    defer s.deinit();
    try expectRect(.{ .x = 10, .y = 10, .w = 80, .h = 20 }, try s.rect("inner"));
    try expectRect(.{ .x = 15, .y = 15, .w = 10, .h = 10 }, try s.rect("a"));
}

test "min height holds a box taller than its content" {
    var s = try layoutOf(100, 100, struct {
        fn f(c: *ui.Context) void {
            const m = named(c, ui.div(c).column().minH(30).wFull(), "m");
            defer m.end();
            box(c, "a", 10, 10);
        }
    }.f);
    defer s.deinit();
    try expectRect(.{ .x = 0, .y = 0, .w = 100, .h = 30 }, try s.rect("m"));
}

test "max height caps a box shorter than its content" {
    var s = try layoutOf(100, 100, struct {
        fn f(c: *ui.Context) void {
            const m = named(c, ui.div(c).column().maxH(15).wFull(), "m");
            defer m.end();
            box(c, "a", 10, 40);
        }
    }.f);
    defer s.deinit();
    try expectRect(.{ .x = 0, .y = 0, .w = 100, .h = 15 }, try s.rect("m"));
}

test "an absolute child takes no gap in a row" {
    var s = try layoutOf(100, 100, struct {
        fn f(c: *ui.Context) void {
            const r = ui.div(c).row().w(100).gap(10);
            defer r.end();
            box(c, "a", 10, 10);
            named(c, ui.div(c).absolute(0, 0).size(5, 5), "pin").end();
            box(c, "b", 10, 10);
        }
    }.f);
    defer s.deinit();
    try expectRect(.{ .x = 20, .y = 0, .w = 10, .h = 10 }, try s.rect("b"));
    try expectRect(.{ .x = 0, .y = 0, .w = 5, .h = 5 }, try s.rect("pin"));
}

test "growing children of a fixed-height column share its free height" {
    var s = try layoutOf(100, 100, struct {
        fn f(c: *ui.Context) void {
            const col = ui.div(c).column().h(100).wFull();
            defer col.end();
            named(c, ui.div(c).grow(1), "top").end();
            box(c, "mid", 10, 20);
            named(c, ui.div(c).grow(3), "bot").end();
        }
    }.f);
    defer s.deinit();
    try expectRect(.{ .x = 0, .y = 0, .w = 100, .h = 20 }, try s.rect("top"));
    try expectRect(.{ .x = 0, .y = 20, .w = 10, .h = 20 }, try s.rect("mid"));
    try expectRect(.{ .x = 0, .y = 40, .w = 100, .h = 60 }, try s.rect("bot"));
}

test "CJK characters are twice as wide as Latin ones" {
    var s = try layoutOf(100, 100, struct {
        fn f(c: *ui.Context) void {
            const r = ui.div(c).row().wFull().itemsStart();
            defer r.end();
            ui.text(c, "中文ab", .{});
            ui.text(c, "x", .{});
        }
    }.f);
    defer s.deinit();
    try expectRect(.{ .x = 0, .y = 0, .w = 30, .h = 12.5 }, try s.rect("中文ab"));
    try expectRect(.{ .x = 30, .y = 0, .w = 5, .h = 12.5 }, try s.rect("x"));
}

test "text wraps at the width of its fixed-width box" {
    var s = try layoutOf(100, 100, struct {
        fn f(c: *ui.Context) void {
            const b = ui.div(c).column().w(30);
            defer b.end();
            ui.text(c, "aa bb cc", .{ .wrap = true });
        }
    }.f);
    defer s.deinit();
    // "aa bb" is 25 wide; "aa bb cc" would be 40: two lines.
    try expectRect(.{ .x = 0, .y = 0, .w = 30, .h = 25 }, try s.rect("aa bb cc"));
}

test "fill on the cross axis overrides align, fill on the main axis grows" {
    var s = try layoutOf(100, 100, struct {
        fn f(c: *ui.Context) void {
            const col = ui.div(c).column().w(100).h(50).itemsStart();
            defer col.end();
            named(c, ui.div(c).wFull().h(10), "a").end();
            named(c, ui.div(c).w(20).hFull(), "b").end();
        }
    }.f);
    defer s.deinit();
    try expectRect(.{ .x = 0, .y = 0, .w = 100, .h = 10 }, try s.rect("a"));
    try expectRect(.{ .x = 0, .y = 10, .w = 20, .h = 40 }, try s.rect("b"));
}

test "max width caps a box that fills the cross axis" {
    var s = try layoutOf(100, 100, struct {
        fn f(c: *ui.Context) void {
            const col = ui.div(c).column().w(100).h(50);
            defer col.end();
            named(c, ui.div(c).wFull().maxW(40).h(10), "c").end();
        }
    }.f);
    defer s.deinit();
    try expectRect(.{ .x = 0, .y = 0, .w = 40, .h = 10 }, try s.rect("c"));
}

test "truncated text is cut to its box and ends in an ellipsis" {
    var s = try layoutOf(100, 100, struct {
        fn f(c: *ui.Context) void {
            const b = ui.div(c).column().w(40);
            defer b.end();
            ui.text(c, "abcdefghij", .{ .truncate = true });
        }
    }.f);
    defer s.deinit();
    const n = try s.t.node("abcdefghij");
    const line = n.content.text.lines[0];
    // 5 per character, "…" is one character: "abcdefg" (35) + 5 = 40.
    try testing.expect(line.ellipsis);
    try testing.expectEqual(@as(u32, 7), line.end);
    try expectRect(.{ .x = 0, .y = 0, .w = 40, .h = 12.5 }, n.rect);
}
