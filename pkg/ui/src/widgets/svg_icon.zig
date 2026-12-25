//! SVG icons rasterized at the window's pixel density and cached between frames.
const std = @import("std");
const svg = @import("zigui_svg");
const Context = @import("../frame/context.zig").Context;
const types = @import("../core/types.zig");
const Image = @import("../render/image.zig").Image;
const media = @import("media.zig");

/// Owns rasterized pixels. Keep it alive while frames that drew from it are presented,
/// typically for the window's lifetime. Not thread-safe.
pub const SvgCache = struct {
    gpa: std.mem.Allocator,
    entries: std.ArrayList(Entry) = .empty,
    /// Sources that failed to render, so a bad file is not retried every frame.
    failed: std.AutoHashMapUnmanaged(u64, void) = .empty,

    const Entry = struct { key: u64, image: svg.Image, used: u64 };
    pub const max_entries = 512;

    pub fn init(gpa: std.mem.Allocator) SvgCache {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *SvgCache) void {
        for (self.entries.items) |e| e.image.deinit(self.gpa);
        self.entries.deinit(self.gpa);
        self.failed.deinit(self.gpa);
        self.* = undefined;
    }

    /// The image for `source` at `side`×`side` device pixels; null if it cannot be rendered.
    /// `tint` set: the SVG's coverage is painted in that color, as GPUI draws UI icons.
    /// `tint` null: the SVG's own colors, with `currentColor` resolved to `current`.
    fn get(
        self: *SvgCache,
        frame: u64,
        source: []const u8,
        side: u32,
        tint: ?types.Color,
        current: types.Color,
    ) ?Image {
        var h = std.hash.Wyhash.init(side);
        h.update(source);
        const paint = tint orelse current;
        h.update(std.mem.asBytes(&[4]f32{ paint.r, paint.g, paint.b, paint.a }));
        h.update(&.{@intFromBool(tint != null)});
        const key = h.final();
        for (self.entries.items) |*e| if (e.key == key) {
            e.used = frame;
            return view(e.image);
        };
        if (self.failed.contains(key)) return null;
        const color: svg.Color = .{ .r = paint.r, .g = paint.g, .b = paint.b, .a = 1 };
        var image = svg.render(self.gpa, source, side, side, color) catch {
            self.failed.put(self.gpa, key, {}) catch {};
            return null;
        };
        if (tint) |t| mask(image.pixels, t);
        if (self.entries.items.len == max_entries) self.evict();
        self.entries.append(self.gpa, .{ .key = key, .image = image, .used = frame }) catch {
            image.deinit(self.gpa);
            return null;
        };
        return view(image);
    }

    /// Drops the least recently used entry. Only entries unused this frame are candidates, so
    /// pixels borrowed by the frame being built stay valid.
    fn evict(self: *SvgCache) void {
        var oldest: usize = 0;
        for (self.entries.items, 0..) |e, i| {
            if (e.used < self.entries.items[oldest].used) oldest = i;
        }
        const e = self.entries.swapRemove(oldest);
        e.image.deinit(self.gpa);
    }
};

fn view(image: svg.Image) Image {
    return .{ .w = image.w, .h = image.h, .pixels = image.pixels };
}

fn mask(pixels: []u32, tint: types.Color) void {
    for (pixels) |*px| {
        const a: f32 = @as(f32, @floatFromInt(px.* >> 24)) / 255 * tint.a;
        const byte = struct {
            fn f(v: f32) u32 {
                return @intFromFloat(@round(std.math.clamp(v, 0, 1) * 255));
            }
        }.f;
        px.* = byte(a) << 24 | byte(tint.r * a) << 16 | byte(tint.g * a) << 8 | byte(tint.b * a);
    }
}

pub const SvgIconOptions = struct {
    /// Logical side in points; defaults to the theme's icon size.
    size: ?f32 = null,
    /// Mono icons take a color (e.g. `theme.muted`); null keeps the file's colors.
    tint: ?types.Color = null,
    /// Accessible name; null for decorative icons.
    label: ?[]const u8 = null,
    /// Optional second SVG to try before drawing the generic glyph.
    fallback_svg: ?[]const u8 = null,
};

/// Draws `source` as an icon box. Falls back to `fallback` when the SVG cannot be rendered.
/// `source` is not retained; the cache owns the pixels.
pub fn svgIcon(
    c: *Context,
    cache: *SvgCache,
    source: []const u8,
    fallback: media.Icon,
    opts: SvgIconOptions,
) void {
    const size = opts.size orelse c.theme.controls.icon_size;
    const side: u32 = @intFromFloat(std.math.clamp(@ceil(size * c.scale), 1, svg.max_side));
    const current = opts.tint orelse c.theme.text;
    const image = cache.get(c.frame_no, source, side, opts.tint, current) orelse blk: {
        const bytes = opts.fallback_svg orelse return media.iconColorSized(c, fallback, opts.label, current, size);
        break :blk cache.get(c.frame_no, bytes, side, opts.tint, current) orelse
            return media.iconColorSized(c, fallback, opts.label, current, size);
    };
    media.image(c, image, opts.label, .{
        .width = .{ .px = size },
        .height = .{ .px = size },
        .shrink = 0,
    }) catch media.iconColorSized(c, fallback, opts.label, current, size);
}
