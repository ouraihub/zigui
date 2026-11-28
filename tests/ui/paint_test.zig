//! The instances a frame paints, in order: tree order, overlays last, clips intersected, all
//! in physical pixels. And glyph coverage from the atlas, pixel by pixel.
const std = @import("std");
const ui = @import("zigui_ui");
const testing = std.testing;
const Instance = ui.Instance;

const z: u8 = 0;

fn painted(comptime f: fn (*ui.Context) void, scale: f32) !ui.Tester {
    const opts: ui.TesterOptions = .{ .size = .{ .w = 100, .h = 100 }, .scale = scale };
    var t = try ui.Tester.init(testing.allocator, opts);
    const V = struct {
        fn view(_: *const u8, c: *ui.Context) void {
            f(c);
        }
    };
    t.frame(ui.View.init(&z, V.view));
    return t;
}

fn red(v: f32) ui.Color {
    return .{ .r = v, .g = 0, .b = 0, .a = 1 };
}

/// The red channel of each instance, which these tests use as its name.
fn order(t: *ui.Tester, buf: []f32) []f32 {
    for (t.ctx.instances.items, 0..) |i, n| buf[n] = i.color[0];
    return buf[0..t.ctx.instances.items.len];
}

test "boxes paint in tree order: a parent before its children, siblings in turn" {
    var t = try painted(struct {
        fn f(c: *ui.Context) void {
            const a = ui.div(c).size(50, 50).bg(red(0.1));
            {
                defer a.end();
                ui.div(c).size(10, 10).bg(red(0.2)).end();
            }
            ui.div(c).size(10, 10).bg(red(0.3)).end();
        }
    }.f, 1);
    defer t.deinit();
    var buf: [8]f32 = undefined;
    try testing.expectEqualSlices(f32, &.{ 0.1, 0.2, 0.3 }, order(&t, &buf));
}

test "an overlay paints after the main layer and escapes its parent's clip" {
    var t = try painted(struct {
        fn f(c: *ui.Context) void {
            const clipper = ui.div(c).size(20, 20).clip().bg(red(0.1));
            {
                defer clipper.end();
                ui.div(c).overlay().absolute(5, 5).size(60, 60).bg(red(0.9)).end();
                ui.div(c).size(40, 40).bg(red(0.2)).end();
            }
            ui.div(c).size(10, 10).bg(red(0.3)).end();
        }
    }.f, 1);
    defer t.deinit();
    var buf: [8]f32 = undefined;
    try testing.expectEqualSlices(f32, &.{ 0.1, 0.2, 0.3, 0.9 }, order(&t, &buf));
    const items = t.ctx.instances.items;
    // The clipped child is cut to its parent; the overlay is not.
    try testing.expectEqual([4]f32{ 0, 0, 20, 20 }, items[1].clip);
    try testing.expectEqual(ui.raster_no_clip, items[3].clip);
}

test "nested clips intersect, and a rounded clip keeps its radius" {
    var t = try painted(struct {
        fn f(c: *ui.Context) void {
            const outer = ui.div(c).column().p(10).size(60, 60).clip();
            defer outer.end();
            const inner = ui.div(c).column().p(0).size(80, 30).clip().rounded(6);
            defer inner.end();
            ui.div(c).size(100, 100).bg(red(0.5)).end();
        }
    }.f, 1);
    defer t.deinit();
    const items = t.ctx.instances.items;
    try testing.expectEqual(@as(usize, 1), items.len);
    // Outer clip 0..60; inner box at 10,10 80×30: x 10..90, y 10..40. Both: 10..60, 10..40.
    try testing.expectEqual([4]f32{ 10, 10, 60, 40 }, items[0].clip);
    try testing.expectEqual(@as(f32, 6), items[0].clip_radius);
}

test "at 2x every rectangle, radius, border and clip is in physical pixels" {
    var t = try painted(struct {
        fn f(c: *ui.Context) void {
            const b = ui.div(c).size(30, 20).clip().bg(red(0.5)).rounded(4).border(red(1), 1);
            defer b.end();
            ui.div(c).size(10, 10).bg(red(0.2)).end();
        }
    }.f, 2);
    defer t.deinit();
    const items = t.ctx.instances.items;
    try testing.expectEqual([4]f32{ 0, 0, 60, 40 }, items[0].rect);
    try testing.expectEqual([4]f32{ 8, 8, 8, 8 }, items[0].radii);
    try testing.expectEqual(@as(f32, 2), items[0].border_width);
    try testing.expectEqual([4]f32{ 0, 0, 20, 20 }, items[1].rect);
    try testing.expectEqual([4]f32{ 0, 0, 60, 40 }, items[1].clip);
    try testing.expectEqual(@as(f32, 8), items[1].clip_radius);
}

test "a box entirely outside its clip is not hit, though it still paints clipped" {
    const S = struct {
        clicks: u32 = 0,
        fn view(s: *@This(), c: *ui.Context) void {
            const clipper = ui.div(c).size(20, 20).clip();
            defer clipper.end();
            const inner = ui.div(c).absolute(30, 30).size(20, 20);
            defer inner.end();
            if (inner.interact(.{ .name = "far" }).clicked) s.clicks += 1;
        }
    };
    var st: S = .{};
    var t = try ui.Tester.init(testing.allocator, .{ .size = .{ .w = 100, .h = 100 } });
    defer t.deinit();
    t.frame(ui.View.init(&st, S.view));
    t.clickAt(.{ .x = 40, .y = 40 });
    try testing.expectEqual(@as(u32, 0), st.clicks);
    try testing.expectEqual(@as(usize, 0), t.ctx.hits.items.len);
}

test "glyph coverage is the atlas texel under each pixel, scaled into the color" {
    var atlas = try ui.text_system.Atlas.init(testing.allocator, 8, 8);
    defer atlas.deinit(testing.allocator);
    const slot = try atlas.reserve(3, 2);
    @memcpy(atlas.row(slot, 0), &[_]u8{ 255, 128, 0 });
    @memcpy(atlas.row(slot, 1), &[_]u8{ 0, 64, 255 });
    var pm = try ui.Pixmap.init(testing.allocator, 6, 4);
    defer pm.deinit(testing.allocator);
    pm.fill(0xffffffff);
    const glyph: Instance = .{
        .rect = .{ 2, 1, 3, 2 },
        .color = .{ 0, 0, 0, 1 },
        .uv = .{ @floatFromInt(slot.x), @floatFromInt(slot.y), 3, 2 },
        .kind = .glyph,
    };
    ui.raster.draw(.{ .pixmap = &pm, .atlas = &atlas }, &.{glyph});
    const gray = struct {
        fn of(px: u32) u32 {
            return (px >> 8) & 0xff;
        }
    }.of;
    // Full coverage: black. Half: mid gray. None: white. Outside the rect: white.
    try testing.expectEqual(@as(u32, 0), gray(pm.at(2, 1)));
    try testing.expect(@abs(@as(i32, @intCast(gray(pm.at(3, 1)))) - 127) <= 1);
    try testing.expectEqual(@as(u32, 255), gray(pm.at(4, 1)));
    try testing.expect(@abs(@as(i32, @intCast(gray(pm.at(3, 2)))) - 191) <= 1);
    try testing.expectEqual(@as(u32, 0), gray(pm.at(4, 2)));
    try testing.expectEqual(@as(u32, 255), gray(pm.at(1, 1)));
    try testing.expectEqual(@as(u32, 255), gray(pm.at(5, 2)));
    try testing.expectEqual(@as(u32, 255), gray(pm.at(2, 3)));
}

test "a glyph is cut by its clip like any instance" {
    var atlas = try ui.text_system.Atlas.init(testing.allocator, 8, 8);
    defer atlas.deinit(testing.allocator);
    const slot = try atlas.reserve(4, 1);
    @memset(atlas.row(slot, 0), 255);
    var pm = try ui.Pixmap.init(testing.allocator, 6, 2);
    defer pm.deinit(testing.allocator);
    pm.fill(0xffffffff);
    ui.raster.draw(.{ .pixmap = &pm, .atlas = &atlas }, &.{.{
        .rect = .{ 0, 0, 4, 1 },
        .color = .{ 0, 0, 0, 1 },
        .uv = .{ @floatFromInt(slot.x), @floatFromInt(slot.y), 4, 1 },
        .clip = .{ 0, 0, 2, 1 },
        .kind = .glyph,
    }});
    try testing.expectEqual(@as(u32, 0xff000000), pm.at(1, 0));
    try testing.expectEqual(@as(u32, 0xffffffff), pm.at(2, 0));
}

test "an instance is 128 bytes, as the GPU buffer reads it" {
    try testing.expectEqual(@as(usize, 128), @sizeOf(Instance));
}
