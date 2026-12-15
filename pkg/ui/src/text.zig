//! The text system interface: line height, widths, wrapping and glyphs placed for painting.
//! Two implementations: `FakeText` (deterministic boxes, for tests) and DirectWrite (U07).
//! Byte offsets, never codepoint indices, identify positions in text.
const std = @import("std");
const Allocator = std.mem.Allocator;

/// CSS font weights. Named values cover common weights; any value in 100..900 is valid.
pub const Weight = enum(u16) {
    regular = 400,
    medium = 500,
    semibold = 600,
    bold = 700,
    _,
};

pub const Feature = struct {
    tag: [4]u8,
    value: u32,
};

/// Font selection borrowed for the call or frame. Missing glyphs use fallbacks in order.
pub const Font = struct {
    family: ?[]const u8 = null,
    fallbacks: []const []const u8 = &.{},
    features: []const Feature = &.{},
};

/// Windows text antialiasing. Subpixel coverage requires an opaque render target;
/// targets with alpha instead use one coverage value for all color channels.
pub const RenderingMode = enum { platform_default, subpixel, grayscale };

pub const TextStyle = struct {
    size: f32 = 14,
    weight: Weight = .regular,
    italic: bool = false,
    mono: bool = false,
    font: Font = .{},
    /// Increment between tab stops in logical points; zero uses the backend default.
    tab_stop: f32 = 0,
    /// Break lines to fit the box's inner width.
    wrap: bool = false,
    /// One line cut to the box's inner width, ending in "…". Ignored when `wrap` is set.
    truncate: bool = false,
};

pub const ellipsis = "…";

/// One laid-out line: `str[start..end]`, excluding the line break that ended it.
pub const Line = struct {
    start: u32,
    end: u32,
    /// Logical points, the ellipsis included.
    width: f32,
    /// Cut short: paint `ellipsis` after `str[start..end]`.
    ellipsis: bool = false,
};

/// `line` cut to the longest prefix that fits `max_w` with an ellipsis after it, at a
/// codepoint boundary, trailing spaces dropped. Unchanged if it already fits. A binary search
/// over prefix widths: O(log n) `width` calls.
pub fn truncate(t: TextSystem, str: []const u8, style: TextStyle, line: Line, max_w: f32) Line {
    if (line.width <= max_w) return line;
    const dots = t.width(ellipsis, style);
    const s = str[line.start..line.end];
    var lo: usize = 0; // fits
    var hi: usize = s.len; // does not fit
    while (hi - lo > 1) {
        var mid = lo + (hi - lo) / 2;
        while (mid > lo and (s[mid] & 0xc0) == 0x80) mid -= 1;
        if (mid == lo) {
            mid = lo + 1;
            while (mid < hi and (s[mid] & 0xc0) == 0x80) mid += 1;
            if (mid == hi) break;
        }
        if (t.width(s[0..mid], style) + dots <= max_w) lo = mid else hi = mid;
    }
    while (lo > 0 and s[lo - 1] == ' ') lo -= 1;
    return .{
        .start = line.start,
        .end = line.start + @as(u32, @intCast(lo)),
        .width = t.width(s[0..lo], style) + dots,
        .ellipsis = true,
    };
}

/// Where a glyph's bitmap sits in the atlas.
pub const Slot = struct {
    x: u16,
    y: u16,
    w: u16,
    h: u16,
};

/// A glyph placed for painting, in physical pixels relative to the line's top-left corner.
/// Whole pixels: the atlas holds bitmaps rasterized at the target scale.
pub const Glyph = struct {
    x: i32,
    y: i32,
    slot: Slot,
    /// Coverage is stored as RGB triplets along each row of the same R8 atlas.
    subpixel: bool = false,

    pub fn pixelWidth(g: Glyph) u16 {
        return if (g.subpixel) g.slot.w / 3 else g.slot.w;
    }
};

/// Single-channel coverage, shelf packed. Owned by a text system; renderers read it.
pub const Atlas = struct {
    w: u16,
    h: u16,
    data: []u8,
    /// Read-only version for renderers; writers use `markDirty` after storing coverage.
    generation: u64 = 0,
    changes: [16]Change = @splat(.{}),

    shelf_x: u16 = 0,
    shelf_y: u16 = 0,
    shelf_h: u16 = 0,

    const Change = struct {
        generation: u64 = 0,
        region: Slot = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    };

    pub const Error = error{AtlasFull} || Allocator.Error;

    pub fn init(gpa: Allocator, w: u16, h: u16) Allocator.Error!Atlas {
        const data = try gpa.alloc(u8, @as(usize, w) * h);
        @memset(data, 0);
        return .{ .w = w, .h = h, .data = data };
    }

    pub fn deinit(a: *Atlas, gpa: Allocator) void {
        gpa.free(a.data);
        a.* = undefined;
    }

    /// Room for a `w`×`h` bitmap, with one blank texel around it so sampling never bleeds.
    pub fn reserve(a: *Atlas, w: u16, h: u16) error{AtlasFull}!Slot {
        const pw = w + 1;
        const ph = h + 1;
        if (pw > a.w or ph > a.h) return error.AtlasFull;
        if (a.shelf_x + pw > a.w) {
            a.shelf_y += a.shelf_h;
            a.shelf_x = 0;
            a.shelf_h = 0;
        }
        if (a.shelf_y + ph > a.h) return error.AtlasFull;
        const slot: Slot = .{ .x = a.shelf_x, .y = a.shelf_y, .w = w, .h = h };
        a.shelf_x += pw;
        a.shelf_h = @max(a.shelf_h, ph);
        return slot;
    }

    pub fn row(a: *Atlas, slot: Slot, y: u16) []u8 {
        const start = (@as(usize, slot.y) + y) * a.w + slot.x;
        return a.data[start..][0..slot.w];
    }

    /// Records an in-bounds coverage write after its pixels have been stored.
    pub fn markDirty(a: *Atlas, region: Slot) void {
        if (region.w == 0 or region.h == 0) return;
        std.debug.assert(@as(u32, region.x) + region.w <= a.w);
        std.debug.assert(@as(u32, region.y) + region.h <= a.h);
        a.generation += 1;
        a.changes[a.generation % a.changes.len] = .{
            .generation = a.generation,
            .region = region,
        };
    }

    /// Returns the union of recorded writes since `previous`, or null for a full upload.
    /// Reset, growth, and missing journal entries require a fresh copy of all pixels.
    pub fn dirtySince(a: *const Atlas, previous: u64) ?Slot {
        if (previous >= a.generation or a.generation - previous > a.changes.len) return null;
        var left = a.w;
        var top = a.h;
        var right: u16 = 0;
        var bottom: u16 = 0;
        for (previous + 1..a.generation + 1) |generation| {
            const change = a.changes[generation % a.changes.len];
            if (change.generation != generation) return null;
            const r = change.region;
            left = @min(left, r.x);
            top = @min(top, r.y);
            right = @max(right, r.x + r.w);
            bottom = @max(bottom, r.y + r.h);
        }
        return .{ .x = left, .y = top, .w = right - left, .h = bottom - top };
    }

    pub fn at(a: *const Atlas, x: usize, y: usize) u8 {
        return a.data[y * a.w + x];
    }

    /// Doubles both sides, up to `max_side`, keeping every slot where it is. False when the
    /// atlas is already that large: the owner resets it instead.
    pub fn grow(a: *Atlas, gpa: Allocator, max_side: u16) Allocator.Error!bool {
        if (a.w >= max_side and a.h >= max_side) return false;
        const nw: u16 = @min(max_side, a.w *| 2);
        const nh: u16 = @min(max_side, a.h *| 2);
        const data = try gpa.alloc(u8, @as(usize, nw) * nh);
        @memset(data, 0);
        for (0..a.h) |y| @memcpy(data[y * nw ..][0..a.w], a.data[y * a.w ..][0..a.w]);
        gpa.free(a.data);
        a.data = data;
        a.w = nw;
        a.h = nh;
        // Shelves keep their places; the current one may now run wider.
        a.generation += 1;
        return true;
    }

    /// Forgets every slot. The owner drops whatever slots it remembered, and the frame that
    /// drew with them is drawn again.
    pub fn reset(a: *Atlas) void {
        @memset(a.data, 0);
        a.shelf_x = 0;
        a.shelf_y = 0;
        a.shelf_h = 0;
        a.generation += 1;
    }
};

pub const TextSystem = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        lineHeight: *const fn (*anyopaque, TextStyle) f32,
        width: *const fn (*anyopaque, []const u8, TextStyle) f32,
        /// Explicit line breaks are retained. Soft breaks use `max_w` only when
        /// `style.wrap` is true. Line boundaries are UTF-8 byte offsets.
        wrap: *const fn (*anyopaque, Allocator, []const u8, TextStyle, f32) Allocator.Error![]Line,
        /// The glyphs of one line at `scale` physical pixels per point, rasterizing misses.
        shapeLine: *const fn (
            *anyopaque,
            Allocator,
            []const u8,
            TextStyle,
            f32,
        ) Atlas.Error![]Glyph,
        atlas: *const fn (*anyopaque) *const Atlas,
        setRenderingMode: ?*const fn (*anyopaque, RenderingMode) void = null,
    };

    pub fn lineHeight(t: TextSystem, style: TextStyle) f32 {
        return t.vtable.lineHeight(t.ptr, style);
    }

    pub fn width(t: TextSystem, str: []const u8, style: TextStyle) f32 {
        return t.vtable.width(t.ptr, str, style);
    }

    pub fn wrap(
        t: TextSystem,
        arena: Allocator,
        str: []const u8,
        style: TextStyle,
        max_w: f32,
    ) Allocator.Error![]Line {
        return t.vtable.wrap(t.ptr, arena, str, style, max_w);
    }

    pub fn shapeLine(
        t: TextSystem,
        arena: Allocator,
        str: []const u8,
        style: TextStyle,
        scale: f32,
    ) Atlas.Error![]Glyph {
        return t.vtable.shapeLine(t.ptr, arena, str, style, scale);
    }

    pub fn atlas(t: TextSystem) *const Atlas {
        return t.vtable.atlas(t.ptr);
    }

    /// Selects coverage for the next frame without invalidating layout or atlas slots.
    pub fn setRenderingMode(t: TextSystem, mode: RenderingMode) void {
        if (t.vtable.setRenderingMode) |set| set(t.ptr, mode);
    }
};

test "atlas shelves wrap to a new row and report when full" {
    var a = try Atlas.init(std.testing.allocator, 10, 6);
    defer a.deinit(std.testing.allocator);
    const s1 = try a.reserve(4, 2);
    const s2 = try a.reserve(4, 2);
    const s3 = try a.reserve(4, 2);
    try std.testing.expectEqual(Slot{ .x = 0, .y = 0, .w = 4, .h = 2 }, s1);
    try std.testing.expectEqual(Slot{ .x = 5, .y = 0, .w = 4, .h = 2 }, s2);
    try std.testing.expectEqual(Slot{ .x = 0, .y = 3, .w = 4, .h = 2 }, s3);
    _ = try a.reserve(4, 2);
    try std.testing.expectError(error.AtlasFull, a.reserve(4, 2));
}

test "a grown atlas keeps its pixels where they were; a reset one starts over" {
    const gpa = std.testing.allocator;
    var a = try Atlas.init(gpa, 4, 4);
    defer a.deinit(gpa);
    const s = try a.reserve(2, 2);
    a.row(s, 1)[1] = 200;
    try std.testing.expect(try a.grow(gpa, 8));
    try std.testing.expectEqual(@as(u8, 200), a.at(1, 1));
    try std.testing.expect(!try a.grow(gpa, 8));
    a.reset();
    try std.testing.expectEqual(@as(u8, 0), a.at(1, 1));
    try std.testing.expectEqual(Slot{ .x = 0, .y = 0, .w = 2, .h = 2 }, try a.reserve(2, 2));
}

test "atlas changes combine across frames and fall back to a full upload after reset" {
    const gpa = std.testing.allocator;
    var atlas = try Atlas.init(gpa, 8, 8);
    defer atlas.deinit(gpa);
    atlas.markDirty(.{ .x = 2, .y = 3, .w = 3, .h = 2 });
    atlas.markDirty(.{ .x = 0, .y = 4, .w = 1, .h = 3 });
    try std.testing.expectEqual(Slot{ .x = 0, .y = 3, .w = 5, .h = 4 }, atlas.dirtySince(0).?);
    const before_reset = atlas.generation;
    atlas.reset();
    const patch: Slot = .{ .x = 1, .y = 1, .w = 1, .h = 1 };
    const after_reset = atlas.generation;
    atlas.markDirty(patch);
    try std.testing.expectEqual(patch, atlas.dirtySince(after_reset).?);
    try std.testing.expect(atlas.dirtySince(before_reset) == null);
    for (0..atlas.changes.len) |_| atlas.markDirty(patch);
    try std.testing.expect(atlas.dirtySince(after_reset) == null);
}
