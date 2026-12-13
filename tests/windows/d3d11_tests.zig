//! Offscreen raster parity on real D3D11 devices, without creating windows.
const std = @import("std");
const testing = std.testing;
const ui = @import("zigui_ui");
const d3d = ui.platform.d3d11;
const Instance = ui.Instance;
const Pixmap = ui.Pixmap;
const raster = ui.raster;
const Atlas = ui.text_system.Atlas;

const clear: [4]f32 = .{ 31.0 / 255.0, 47.0 / 255.0, 15.0 / 255.0, 127.0 / 255.0 };

const scene = [_]Instance{
    .{
        .kind = .shadow,
        .rect = .{ -2, -2, 33, 27 },
        .uv = .{ 4.5, 3.25, 19.75, 15.5 },
        .radii = .{ 3, 0, 0, 0 },
        .extra = .{ 2.25, 0, 0, 0 },
        .color = .{ 0, 0, 0, 0.75 },
    },
    .{
        .kind = .quad,
        .rect = .{ 2.2, 1.85, 23.7, 21.6 },
        .color = .{ 0.65, 0.1, 0.4, 0.8 },
        .radii = .{ 3.4, 8, 0.5, 6 },
        .border_color = .{ 0, 0.5, 0.3, 0.7 },
        .border_width = 1.75,
        .clip = .{ 1.25, 2.85, 23.8, 22.9 },
        .clip_radius = 4.75,
    },
    .{
        .kind = .segment,
        .rect = .{ 5, 4, 32, 25 },
        .uv = .{ 7.75, 7.1, 35.2, 26.4 },
        .extra = .{ 2.4, 4.5, 2, -1.25 },
        .color = .{ 0.7, 0.6, 0.1, 0.8 },
        .clip = .{ 7, 7.1, 31.8, 26.5 },
    },
    .{
        .kind = .triangle,
        .rect = .{ 16.3, 9.8, 26.2, 18.3 },
        .uv = .{ 16.8, 10.3, 22.6, 26.9 },
        .extra = .{ 41.8, 14.1, 5, 0 },
        .color = .{ 0.1, 0.3, 0.4, 0.45 },
    },
    .{
        .kind = .glyph,
        .rect = .{ 42, 28, 6, 5 },
        .uv = .{ 1, 2, 6, 5 },
        .color = .{ 0.25, 0.75, 0.5, 1 },
    },
};

test "D3D11 WARP readback matches CPU rasterization" {
    var renderer = try d3d.Renderer.init(.warp);
    defer renderer.deinit();
    try testing.expectEqual(d3d.Driver.warp, renderer.activeDriver());
    try exercise(&renderer);
}

test "D3D11 hardware readback matches CPU rasterization when available" {
    var renderer = d3d.Renderer.init(.hardware) catch |err| switch (err) {
        error.D3DUnavailable => return @import("test_policy").missing(
            "D3D11 hardware readback",
            "hardware driver unavailable",
        ),
        else => return err,
    };
    defer renderer.deinit();
    try testing.expectEqual(d3d.Driver.hardware, renderer.activeDriver());
    try exercise(&renderer);
}

test "WARP blends independent subpixels only over an opaque clear" {
    var renderer = try d3d.Renderer.init(.warp);
    defer renderer.deinit();
    var atlas = try Atlas.init(testing.allocator, 8, 2);
    defer atlas.deinit(testing.allocator);
    const slot = try atlas.reserve(6, 1);
    @memcpy(atlas.row(slot, 0), &[_]u8{ 255, 0, 0, 0, 255, 0 });
    atlas.markDirty(slot);
    const glyph: Instance = .{
        .kind = .glyph_subpixel,
        .rect = .{ 0, 0, 2, 1 },
        .uv = .{ 0, 0, 2, 1 },
        .color = .{ 0, 0, 0, 0.5 },
    };
    var gpu = try Pixmap.init(testing.allocator, 2, 1);
    defer gpu.deinit(testing.allocator);
    var cpu = try Pixmap.init(testing.allocator, 2, 1);
    defer cpu.deinit(testing.allocator);
    for ([_][4]f32{ @splat(1), @splat(0) }) |background| {
        try renderer.renderOffscreen(&gpu, &atlas, &.{glyph}, &.{}, background);
        cpu.fill(raster.blend(0, background, 1));
        raster.draw(.{ .pixmap = &cpu, .atlas = &atlas, .opaque_target = background[3] == 1 }, &.{glyph});
        for (cpu.data, gpu.data) |expected, actual| {
            for ([_]u5{ 0, 8, 16, 24 }) |shift| {
                const a: i16 = @intCast((expected >> shift) & 255);
                const b: i16 = @intCast((actual >> shift) & 255);
                try testing.expect(@abs(a - b) <= 1);
            }
        }
        if (background[3] == 1) {
            try testing.expectEqual(@as(u32, 0xff80ffff), cpu.data[0]);
            try testing.expectEqual(@as(u32, 0xffff80ff), cpu.data[1]);
        } else {
            try testing.expectEqual(@as(u32, 0x2b000000), cpu.data[0]);
            try testing.expectEqual(cpu.data[0], cpu.data[1]);
        }
    }
}

const images = [_]ui.Image{
    .{ .w = 2, .h = 1, .pixels = &.{ 0xff305090, 0x80204020 } },
    .{ .w = 2, .h = 1, .pixels = &.{ 0xff804030, 0x00000000 } },
};

fn exercise(renderer: *d3d.Renderer) !void {
    var atlas = try Atlas.init(testing.allocator, 8, 8);
    defer atlas.deinit(testing.allocator);
    for (atlas.data, 0..) |*coverage, i| coverage.* = @truncate(i * 19);
    atlas.markDirty(.{ .x = 0, .y = 0, .w = atlas.w, .h = atlas.h });
    // More than the initial buffer capacity; the off-target instances must not draw.
    var many: [257]Instance = @splat(.{
        .kind = .quad,
        .rect = .{ -500, -500, 5, 5 },
        .color = .{ 1, 0, 0, 1 },
    });
    @memcpy(many[many.len - scene.len ..], &scene);
    try compare(renderer, &atlas, &scene, 61, 39);
    const media = scene[0..1].* ++ [_]Instance{
        .{ .kind = .image, .rect = .{ 3, 5, 20, 20 }, .color = @splat(1) },
        .{
            .kind = .image,
            .rect = .{ 30, 3, 20, 20 },
            .color = @splat(1),
            .extra = .{ 1, 0, 0, 0 },
            .clip = .{ 31, 4, 47, 22 },
        },
    } ++ scene[1..].*;
    try compare(renderer, &atlas, &media, 61, 39);
    try compare(renderer, &atlas, &many, 61, 39);
    const x = 3;
    const y = 5;
    atlas.data[y * 8 + x] = 0xff;
    atlas.markDirty(.{ .x = x, .y = y, .w = 1, .h = 1 });
    try compare(renderer, &atlas, &scene, 61, 39);
    try testing.expect(try atlas.grow(testing.allocator, 16));
    try compare(renderer, &atlas, &scene, 62, 40);
    atlas.reset();
    try compare(renderer, &atlas, &scene, 62, 40);
    try compare(renderer, &atlas, &.{}, 17, 11);
}

fn compare(
    renderer: *d3d.Renderer,
    atlas: *const Atlas,
    instances: []const Instance,
    width: u32,
    height: u32,
) !void {
    var gpu = try Pixmap.init(testing.allocator, width, height);
    defer gpu.deinit(testing.allocator);
    var cpu = try Pixmap.init(testing.allocator, width, height);
    defer cpu.deinit(testing.allocator);
    try renderer.renderOffscreen(&gpu, atlas, instances, &images, clear);
    cpu.fill(raster.blend(0, clear, 1));
    raster.draw(.{ .pixmap = &cpu, .atlas = atlas, .images = &images }, instances);
    for (cpu.data, gpu.data, 0..) |expected, actual, index| {
        for ([_]u5{ 0, 8, 16, 24 }) |shift| {
            const a: i16 = @intCast((expected >> shift) & 255);
            const b: i16 = @intCast((actual >> shift) & 255);
            if (@abs(a - b) > 2) {
                std.debug.print("({d},{d}): CPU 0x{x:0>8}, D3D 0x{x:0>8}\n", .{
                    index % width, index / width, expected, actual,
                });
                return error.PixelMismatch;
            }
        }
    }
}
