//! Scrolling boxes: content laid out at full size, moved by the offset, clamped, nested, and
//! clipping what they hold.
const std = @import("std");
const ui = @import("zigui_ui");
const kit = @import("layout_kit.zig");
const testing = std.testing;

const expectRect = kit.expectRect;
const box = kit.box;
const named = kit.named;

/// Ten 20-high rows in a 50-high scrolling column: 200 of content, 150 to scroll.
const List = struct {
    fn view(_: *const u8, c: *ui.Context) void {
        const outer = ui.div(c).column().wFull();
        defer outer.end();
        const list = named(c, ui.div(c).column().scrollY().w(100).h(50), "list");
        defer list.end();
        for (0..10) |i| {
            c.keyInt(i);
            box(c, row_names[i], 100, 20);
        }
    }

    const row_names = [_][]const u8{ "r0", "r1", "r2", "r3", "r4", "r5", "r6", "r7", "r8", "r9" };
};

const z: u8 = 0;

fn listTester() !ui.Tester {
    var t = try ui.Tester.init(testing.allocator, .{ .size = .{ .w = 100, .h = 100 } });
    t.frame(ui.View.init(&z, List.view));
    return t;
}

test "a scrolling column keeps its size and lays its rows out at full height" {
    var t = try listTester();
    defer t.deinit();
    try expectRect(.{ .x = 0, .y = 0, .w = 100, .h = 50 }, try t.find("list"));
    try expectRect(.{ .x = 0, .y = 180, .w = 100, .h = 20 }, try t.find("r9"));
    const id = (try t.node("list")).id;
    try testing.expectEqual(@as(f32, 0), t.ctx.scrollOffset(id).y);
}

test "the wheel moves the rows by the offset" {
    var t = try listTester();
    defer t.deinit();
    try t.scroll("list", .{ .y = 30 });
    try expectRect(.{ .x = 0, .y = -30, .w = 100, .h = 20 }, try t.find("r0"));
    try expectRect(.{ .x = 0, .y = 10, .w = 100, .h = 20 }, try t.find("r2"));
}

test "the offset stops at the end of the content and at the start" {
    var t = try listTester();
    defer t.deinit();
    try t.scroll("list", .{ .y = 1000 });
    const id = (try t.node("list")).id;
    try testing.expectEqual(@as(f32, 150), t.ctx.scrollOffset(id).y);
    try expectRect(.{ .x = 0, .y = 30, .w = 100, .h = 20 }, try t.find("r9"));
    try t.scroll("list", .{ .y = -1000 });
    try testing.expectEqual(@as(f32, 0), t.ctx.scrollOffset(id).y);
}

test "the wheel outside a scrolling box moves nothing" {
    var t = try listTester();
    defer t.deinit();
    t.scrollAt(.{ .x = 50, .y = 80 }, .{ .y = 30 });
    try expectRect(.{ .x = 0, .y = 0, .w = 100, .h = 20 }, try t.find("r0"));
}

/// A 40-high inner list inside a 60-high outer one, with 30 above it and 100 below.
const Nested = struct {
    fn view(_: *const u8, c: *ui.Context) void {
        const outer = named(c, ui.div(c).column().scrollY().w(100).h(60), "outer");
        defer outer.end();
        box(c, "above", 100, 30);
        {
            const inner = named(c, ui.div(c).column().scrollY().w(100).h(40), "inner");
            defer inner.end();
            box(c, "i0", 100, 50);
            box(c, "i1", 100, 50);
        }
        box(c, "below", 100, 100);
    }
};

test "the inner box scrolls first, and passes the wheel on at its end" {
    var t = try ui.Tester.init(testing.allocator, .{ .size = .{ .w = 100, .h = 100 } });
    defer t.deinit();
    t.frame(ui.View.init(&z, Nested.view));
    try expectRect(.{ .x = 0, .y = 30, .w = 100, .h = 40 }, try t.find("inner"));
    // The pointer is over the inner list: it moves, the outer one does not.
    t.scrollAt(.{ .x = 50, .y = 50 }, .{ .y = 25 });
    try expectRect(.{ .x = 0, .y = 5, .w = 100, .h = 50 }, try t.find("i0"));
    try expectRect(.{ .x = 0, .y = 0, .w = 100, .h = 30 }, try t.find("above"));
    // Inner max is 60: 35 more reaches it; the next turn goes to the outer list.
    t.scrollAt(.{ .x = 50, .y = 50 }, .{ .y = 35 });
    t.scrollAt(.{ .x = 50, .y = 50 }, .{ .y = 20 });
    try expectRect(.{ .x = 0, .y = -20, .w = 100, .h = 30 }, try t.find("above"));
    try expectRect(.{ .x = 0, .y = 10, .w = 100, .h = 40 }, try t.find("inner"));
}

test "a horizontal scroller lays a row out at its full width" {
    var s = try kit.layoutOf(100, 100, struct {
        fn f(c: *ui.Context) void {
            const r = named(c, ui.div(c).row().scrollX().w(50).h(20), "strip");
            defer r.end();
            box(c, "a", 40, 20);
            box(c, "b", 40, 20);
        }
    }.f);
    defer s.deinit();
    try expectRect(.{ .x = 0, .y = 0, .w = 50, .h = 20 }, try s.rect("strip"));
    try expectRect(.{ .x = 40, .y = 0, .w = 40, .h = 20 }, try s.rect("b"));
    s.t.scrollAt(.{ .x = 25, .y = 10 }, .{ .x = 100 });
    try expectRect(.{ .x = 10, .y = 0, .w = 40, .h = 20 }, try s.rect("b"));
}

test "a scroller that grows in a column shrinks to the room left, not its content" {
    var s = try kit.layoutOf(100, 100, struct {
        fn f(c: *ui.Context) void {
            const col = ui.div(c).column().size(100, 100);
            defer col.end();
            box(c, "header", 100, 20);
            const body = named(c, ui.div(c).column().scrollY().grow(1).wFull(), "body");
            defer body.end();
            box(c, "tall", 100, 500);
        }
    }.f);
    defer s.deinit();
    try expectRect(.{ .x = 0, .y = 20, .w = 100, .h = 80 }, try s.rect("body"));
    try expectRect(.{ .x = 0, .y = 20, .w = 100, .h = 500 }, try s.rect("tall"));
}

test "when the content gets shorter the offset is clamped again" {
    const S = struct {
        rows: usize = 10,
        fn view(s: *const @This(), c: *ui.Context) void {
            const list = named(c, ui.div(c).column().scrollY().w(100).h(50), "list");
            defer list.end();
            for (0..s.rows) |i| {
                c.keyInt(i);
                box(c, List.row_names[i], 100, 20);
            }
        }
    };
    var st: S = .{};
    var t = try ui.Tester.init(testing.allocator, .{ .size = .{ .w = 100, .h = 100 } });
    defer t.deinit();
    t.frame(ui.View.init(&st, S.view));
    try t.scroll("list", .{ .y = 150 });
    st.rows = 4;
    t.frame(ui.View.init(&st, S.view));
    // 80 of content in 50: at most 30.
    const id = (try t.node("list")).id;
    try testing.expectEqual(@as(f32, 30), t.ctx.scrollOffset(id).y);
    try expectRect(.{ .x = 0, .y = 30, .w = 100, .h = 20 }, try t.find("r3"));
}

test "rows scrolled out of view are clipped from painting and hit testing" {
    const S = struct {
        clicks: u32 = 0,
        fn view(s: *@This(), c: *ui.Context) void {
            const list = named(c, ui.div(c).column().scrollY().w(100).h(30), "list");
            defer list.end();
            if (ui.button(c, "Top", .{}).clicked) s.clicks += 1;
            box(c, "filler", 100, 100);
        }
    };
    var st: S = .{};
    var t = try ui.Tester.init(testing.allocator, .{ .size = .{ .w = 100, .h = 100 } });
    defer t.deinit();
    t.frame(ui.View.init(&st, S.view));
    try t.scroll("list", .{ .y = 60 });
    // The button is above the list now: a click at its old place hits nothing.
    t.clickAt(.{ .x = 10, .y = 5 });
    try testing.expectEqual(@as(u32, 0), st.clicks);
    for (t.ctx.instances.items) |inst| try testing.expect(inst.clip[3] <= 30);
}
