//! Layout through the public builders, with the fake text system (see layout_kit.zig).
const std = @import("std");
const ui = @import("zigui_ui");
const kit = @import("layout_kit.zig");

const layoutOf = kit.layoutOf;
const expectRect = kit.expectRect;
const box = kit.box;
const named = kit.named;

test "a column stacks children with gap and padding, stretching their width" {
    var s = try layoutOf(200, 100, struct {
        fn f(c: *ui.Context) void {
            const col = ui.div(c).column().p(10).gap(5).wFull();
            defer col.end();
            const a = named(c, ui.div(c).h(20), "a");
            a.end();
            box(c, "b", 50, 30);
        }
    }.f);
    defer s.deinit();
    try expectRect(.{ .x = 10, .y = 10, .w = 180, .h = 20 }, try s.rect("a"));
    // A fixed width is kept even when the column stretches.
    try expectRect(.{ .x = 10, .y = 35, .w = 50, .h = 30 }, try s.rect("b"));
}

test "a row shares free room among growing children by weight" {
    var s = try layoutOf(300, 50, struct {
        fn f(c: *ui.Context) void {
            const r = ui.div(c).row().wFull().gap(10);
            defer r.end();
            box(c, "fixed", 40, 10);
            named(c, ui.div(c).grow(1).h(10), "one").end();
            named(c, ui.div(c).grow(2).h(10), "two").end();
        }
    }.f);
    defer s.deinit();
    // 300 - 40 - 2 gaps = 240 free: 80 and 160.
    try expectRect(.{ .x = 0, .y = 0, .w = 40, .h = 10 }, try s.rect("fixed"));
    try expectRect(.{ .x = 50, .y = 0, .w = 80, .h = 10 }, try s.rect("one"));
    try expectRect(.{ .x = 140, .y = 0, .w = 160, .h = 10 }, try s.rect("two"));
}

test "fill on the main axis splits the room evenly" {
    var s = try layoutOf(100, 20, struct {
        fn f(c: *ui.Context) void {
            const r = ui.div(c).row().wFull();
            defer r.end();
            named(c, ui.div(c).wFull().h(10), "l").end();
            named(c, ui.div(c).wFull().h(10), "r").end();
        }
    }.f);
    defer s.deinit();
    try expectRect(.{ .x = 0, .y = 0, .w = 50, .h = 10 }, try s.rect("l"));
    try expectRect(.{ .x = 50, .y = 0, .w = 50, .h = 10 }, try s.rect("r"));
}

test "a grower capped by its max width hands the rest to the others" {
    var s = try layoutOf(200, 20, struct {
        fn f(c: *ui.Context) void {
            const r = ui.div(c).row().wFull();
            defer r.end();
            named(c, ui.div(c).grow(1).maxW(30).h(10), "capped").end();
            named(c, ui.div(c).grow(1).h(10), "rest").end();
        }
    }.f);
    defer s.deinit();
    try expectRect(.{ .x = 0, .y = 0, .w = 30, .h = 10 }, try s.rect("capped"));
    try expectRect(.{ .x = 30, .y = 0, .w = 170, .h = 10 }, try s.rect("rest"));
}

test "a shrinker held by its min width leaves the shortfall to the others" {
    var s = try layoutOf(200, 20, struct {
        fn f(c: *ui.Context) void {
            const r = ui.div(c).row().wFull();
            defer r.end();
            named(c, ui.div(c).w(300).shrink(1).minW(180).h(10), "held").end();
            named(c, ui.div(c).w(100).shrink(1).h(10), "rest").end();
        }
    }.f);
    defer s.deinit();
    // Unclamped: 150 and 50. The first is held at 180, so the second takes 20.
    try expectRect(.{ .x = 0, .y = 0, .w = 180, .h = 10 }, try s.rect("held"));
    try expectRect(.{ .x = 180, .y = 0, .w = 20, .h = 10 }, try s.rect("rest"));
}

test "shrink shares a shortfall by base size" {
    var s = try layoutOf(100, 20, struct {
        fn f(c: *ui.Context) void {
            const r = ui.div(c).row().wFull();
            defer r.end();
            named(c, ui.div(c).w(100).shrink(1).h(10), "a").end();
            named(c, ui.div(c).w(50).shrink(1).h(10), "b").end();
        }
    }.f);
    defer s.deinit();
    // 50 short, weighted 100:50.
    try expectRect(.{ .x = 0, .y = 0, .w = 66.667, .h = 10 }, try s.rect("a"));
    try expectRect(.{ .x = 66.667, .y = 0, .w = 33.333, .h = 10 }, try s.rect("b"));
}

test "justify and align place children" {
    var s = try layoutOf(100, 100, struct {
        fn f(c: *ui.Context) void {
            const col = ui.div(c).column().sizeFull().center();
            defer col.end();
            box(c, "mid", 20, 10);
            const r = ui.div(c).row().w(100).justifyBetween().itemsEnd().h(30);
            defer r.end();
            box(c, "first", 10, 10);
            box(c, "last", 10, 20);
        }
    }.f);
    defer s.deinit();
    // Column content: 10 + 30 = 40 high, centered in 100: starts at 30.
    try expectRect(.{ .x = 40, .y = 30, .w = 20, .h = 10 }, try s.rect("mid"));
    try expectRect(.{ .x = 0, .y = 60, .w = 10, .h = 10 }, try s.rect("first"));
    try expectRect(.{ .x = 90, .y = 50, .w = 10, .h = 20 }, try s.rect("last"));
}

test "wrapping text gets taller in a narrow column, and a row sizes to its text" {
    var s = try layoutOf(60, 200, struct {
        fn f(c: *ui.Context) void {
            const col = ui.div(c).column().wFull();
            defer col.end();
            ui.text(c, "aaaa bbbb cccc", .{ .wrap = true });
            const r = ui.div(c).row().wFull().gap(10);
            defer r.end();
            box(c, "marker", 10, 5);
            ui.text(c, "xx yy zz ww", .{ .wrap = true });
        }
    }.f);
    defer s.deinit();
    // 60 wide, 5 per character: "aaaa bbbb" is 45, then "cccc": two lines of 12.5.
    try expectRect(.{ .x = 0, .y = 0, .w = 60, .h = 25 }, try s.rect("aaaa bbbb cccc"));
    // "xx yy zz ww" asks for 55 but the row has 60 - 10 - 10 = 40 for it: it shrinks, and
    // wraps to "xx yy zz" (40) and "ww".
    try expectRect(.{ .x = 20, .y = 25, .w = 40, .h = 25 }, try s.rect("xx yy zz ww"));
}

test "absolute boxes sit at their offset and take no room" {
    var s = try layoutOf(100, 100, struct {
        fn f(c: *ui.Context) void {
            const col = ui.div(c).column().p(10).wFull();
            defer col.end();
            named(c, ui.div(c).absolute(5, 7).size(8, 8), "pin").end();
            box(c, "flow", 20, 20);
        }
    }.f);
    defer s.deinit();
    try expectRect(.{ .x = 15, .y = 17, .w = 8, .h = 8 }, try s.rect("pin"));
    try expectRect(.{ .x = 10, .y = 10, .w = 20, .h = 20 }, try s.rect("flow"));
}
