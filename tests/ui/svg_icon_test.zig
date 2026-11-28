//! `ui.svgIcon` through the public API: device-pixel size, tint, fallback and cache reuse.
const std = @import("std");
const ui = @import("zigui_ui");
const testing = std.testing;

const square = "<svg viewBox=\"0 0 16 16\"><rect x=\"0\" y=\"0\" width=\"16\" height=\"16\" fill=\"#000\"/></svg>";

const Fixture = struct {
    cache: *ui.SvgCache,
    source: []const u8,
    tint: ?ui.Color,

    fn view(f: *Fixture, c: *ui.Context) void {
        ui.svgIcon(c, f.cache, f.source, .file, .{ .size = 16, .tint = f.tint, .label = "File icon" });
    }
};

test "renders at device pixels, tints mono icons and reuses the cached pixels" {
    var cache = ui.SvgCache.init(testing.allocator);
    defer cache.deinit();
    var f: Fixture = .{ .cache = &cache, .source = square, .tint = .hex(0x336699) };
    var t = try ui.Tester.init(testing.allocator, .{ .size = .{ .w = 64, .h = 64 } });
    defer t.deinit();
    t.ctx.scale = 2;
    const view = ui.View.init(&f, Fixture.view);
    t.frame(view);
    const node = try t.node("File icon");
    const image = node.content.image;
    try testing.expectEqual(@as(u32, 32), image.w);
    try testing.expectEqual(@as(u32, 0xff336699), image.pixels[5 * 32 + 5]);
    try testing.expectEqual(@as(f32, 16), node.rect.w);
    t.frame(view);
    try testing.expectEqual(image.pixels.ptr, (try t.node("File icon")).content.image.pixels.ptr);
}

test "an unrenderable icon falls back to the built-in glyph" {
    var cache = ui.SvgCache.init(testing.allocator);
    defer cache.deinit();
    var f: Fixture = .{ .cache = &cache, .source = "<svg><script/></svg>", .tint = null };
    var t = try ui.Tester.init(testing.allocator, .{ .size = .{ .w = 64, .h = 64 } });
    defer t.deinit();
    t.frame(ui.View.init(&f, Fixture.view));
    try testing.expect((try t.node("File icon")).content != .image);
}
