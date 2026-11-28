//! Pixels the CPU renderer puts down for each instance kind, checked at points whose answer
//! is known: inside, outside, on an edge, in a border, under a clip.
const std = @import("std");
const ui = @import("zigui_ui");
const snapshot = @import("snapshot.zig");
const testing = std.testing;
const Instance = ui.Instance;

const red: [4]f32 = .{ 1, 0, 0, 1 };
const blue: [4]f32 = .{ 0, 0, 1, 1 };

fn drawOn(w: u32, h: u32, instances: []const Instance) !ui.Pixmap {
    var pm = try ui.Pixmap.init(testing.allocator, w, h);
    pm.fill(0xffffffff);
    var atlas = try ui.text_system.Atlas.init(testing.allocator, 4, 4);
    defer atlas.deinit(testing.allocator);
    ui.raster.draw(.{ .pixmap = &pm, .atlas = &atlas }, instances);
    return pm;
}

fn alpha(px: u32) u32 {
    return px >> 24;
}

fn redOf(px: u32) u32 {
    return (px >> 16) & 0xff;
}

fn blueOf(px: u32) u32 {
    return px & 0xff;
}

test "a square quad covers exactly its pixels" {
    var pm = try drawOn(10, 10, &.{.{ .rect = .{ 2, 2, 4, 4 }, .color = red, .kind = .quad }});
    defer pm.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 0xffff0000), pm.at(2, 2));
    try testing.expectEqual(@as(u32, 0xffff0000), pm.at(5, 5));
    try testing.expectEqual(@as(u32, 0xffffffff), pm.at(6, 5));
    try testing.expectEqual(@as(u32, 0xffffffff), pm.at(1, 2));
}

test "rounded corners leave the corner pixel background and keep the middle filled" {
    var pm = try drawOn(20, 20, &.{.{
        .rect = .{ 0, 0, 20, 20 },
        .color = red,
        .radii = @splat(8),
        .kind = .quad,
    }});
    defer pm.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 0xffffffff), pm.at(0, 0));
    try testing.expectEqual(@as(u32, 0xffff0000), pm.at(10, 10));
    try testing.expectEqual(@as(u32, 0xffff0000), pm.at(0, 10)); // straight edge, full
    // On the arc: partly covered, so neither pure white nor pure red.
    const edge = pm.at(2, 2);
    try testing.expect(edge != 0xffffffff and edge != 0xffff0000);
}

test "a border is drawn between the edge and its inset, fill inside" {
    var pm = try drawOn(20, 20, &.{.{
        .rect = .{ 0, 0, 20, 20 },
        .color = blue,
        .border_color = red,
        .border_width = 3,
        .kind = .quad,
    }});
    defer pm.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 0xffff0000), pm.at(1, 10));
    try testing.expectEqual(@as(u32, 0xff0000ff), pm.at(10, 10));
    try testing.expectEqual(@as(u32, 0xff0000ff), pm.at(3, 10));
}

test "half-transparent color blends with what is under it" {
    const half_red: [4]f32 = .{ 0.5, 0, 0, 0.5 };
    var pm = try drawOn(4, 4, &.{.{ .rect = .{ 0, 0, 4, 4 }, .color = half_red, .kind = .quad }});
    defer pm.deinit(testing.allocator);
    const px = pm.at(1, 1);
    try testing.expectEqual(@as(u32, 255), alpha(px));
    try testing.expectEqual(@as(u32, 255), redOf(px));
    // White under half-opaque red: green and blue halve.
    try testing.expectEqual(@as(u32, 128), blueOf(px));
}

test "a clip cuts an instance off at its edge" {
    var pm = try drawOn(10, 10, &.{.{
        .rect = .{ 0, 0, 10, 10 },
        .color = red,
        .clip = .{ 0, 0, 5, 10 },
        .kind = .quad,
    }});
    defer pm.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 0xffff0000), pm.at(4, 5));
    try testing.expectEqual(@as(u32, 0xffffffff), pm.at(5, 5));
}

test "a segment covers its width and not beyond, and dashes leave gaps" {
    var pm = try drawOn(40, 10, &.{.{
        .rect = .{ 0, 0, 40, 10 },
        .color = red,
        .uv = .{ 2, 5, 38, 5 },
        .extra = .{ 2, 0, 0, 0 },
        .kind = .segment,
    }});
    defer pm.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 0xffff0000), pm.at(20, 4));
    try testing.expectEqual(@as(u32, 0xffffffff), pm.at(20, 7));
    var dashed = try drawOn(40, 10, &.{.{
        .rect = .{ 0, 0, 40, 10 },
        .color = red,
        .uv = .{ 0, 5, 40, 5 },
        .extra = .{ 2, 6, 4, 0 },
        .kind = .segment,
    }});
    defer dashed.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 0xffff0000), dashed.at(2, 4)); // in the first dash
    try testing.expectEqual(@as(u32, 0xffffffff), dashed.at(8, 4)); // in the first gap
    try testing.expectEqual(@as(u32, 0xffff0000), dashed.at(12, 4)); // in the second dash
}

test "a triangle fills inside its edges only" {
    var pm = try drawOn(20, 20, &.{.{
        .rect = .{ 0, 0, 20, 20 },
        .color = red,
        .uv = .{ 0, 0, 20, 0 },
        .extra = .{ 0, 20, 7, 0 },
        .kind = .triangle,
    }});
    defer pm.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 0xffff0000), pm.at(3, 3));
    try testing.expectEqual(@as(u32, 0xffffffff), pm.at(15, 15));
}

test "a shadow is darkest under its box and fades outward" {
    var pm = try drawOn(60, 60, &.{.{
        .rect = .{ 0, 0, 60, 60 },
        .color = .{ 0, 0, 0, 0.5 },
        .uv = .{ 20, 20, 20, 20 },
        .extra = .{ 4, 0, 0, 0 },
        .kind = .shadow,
    }});
    defer pm.deinit(testing.allocator);
    const center = redOf(pm.at(30, 30));
    const near = redOf(pm.at(42, 30));
    const far = redOf(pm.at(55, 30));
    try testing.expect(center < near and near < far);
    try testing.expectEqual(@as(u32, 255), far);
}

test "snapshot: a canvas chart with axes, a dashed grid line, an area and labels" {
    const Chart = struct {
        fn view(_: *const u8, c: *ui.Context) void {
            const root = ui.div(c).column().sizeFull().p(8).bg(c.theme.background);
            defer root.end();
            const cv = ui.canvas(c, .{ .width = .fill, .height = .fill });
            const w = cv.size.w;
            const h = cv.size.h;
            if (w == 0) return;
            const th = c.theme;
            const base = h - 16;
            cv.line(.{ .x = 24, .y = base }, .{ .x = w, .y = base }, .{ .color = th.muted });
            cv.line(.{ .x = 24, .y = 8 }, .{ .x = 24, .y = base }, .{ .color = th.muted });
            cv.line(.{ .x = 24, .y = base / 2 }, .{ .x = w, .y = base / 2 }, .{
                .color = th.border,
                .dash = .{ 4, 3 },
            });
            const ys = [_]f32{ 0.2, 0.5, 0.35, 0.8, 0.6, 0.9 };
            var pts: [ys.len + 2]ui.Point = undefined;
            const step = (w - 32) / @as(f32, ys.len - 1);
            for (ys, 0..) |v, i| {
                const x = 28 + step * @as(f32, @floatFromInt(i));
                pts[i] = .{ .x = x, .y = base - v * (base - 12) };
            }
            pts[ys.len] = .{ .x = pts[ys.len - 1].x, .y = base };
            pts[ys.len + 1] = .{ .x = pts[0].x, .y = base };
            cv.fill(&pts, th.accent.withAlpha(0.2));
            cv.polyline(pts[0..ys.len], .{ .width = 2, .color = th.accent });
            for (pts[0..ys.len]) |p| cv.circle(p, 3, th.accent);
            cv.text(.{ .x = 2, .y = 2 }, "100", .{ .size = 10 }, th.muted);
            cv.text(.{ .x = 2, .y = base - 6 }, "0", .{ .size = 10 }, th.muted);
        }
    };
    var t = try ui.Tester.init(testing.allocator, .{ .size = .{ .w = 240, .h = 140 } });
    defer t.deinit();
    const z: u8 = 0;
    t.frame(ui.View.init(&z, Chart.view));
    // The canvas has no size in its first frame; the next frame draws it.
    t.frame(t.view.?);
    var pm = try t.render(.white);
    defer pm.deinit(testing.allocator);
    try snapshot.expect(pm, "canvas_chart");
}
