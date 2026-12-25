//! Glyphs of a laid-out line: a text renderer DirectWrite calls back with each glyph run
//! (fallback fonts included), and the rasterizer that puts each glyph's coverage in the atlas
//! once per face, glyph, pixel size, quarter-pixel phase and coverage mode.
const std = @import("std");
const Allocator = std.mem.Allocator;
const api = @import("dwrite_api.zig");
const text = @import("../../../text/system.zig");
const Com = api.Com;

pub const GlyphKey = struct {
    face: usize,
    glyph: u16,
    /// The em size in physical pixels, as bits.
    em_px: u32,
    /// Horizontal subpixel position, quarters of a pixel.
    phase: u2,
    coverage: api.Coverage,
};

/// A rasterized glyph: where its bitmap is, relative to its pen position on the baseline.
/// `slot == null` for glyphs with no ink (spaces).
pub const GlyphEntry = struct {
    slot: ?text.Slot,
    left: i32 = 0,
    top: i32 = 0,
};

pub const Cache = std.AutoHashMapUnmanaged(GlyphKey, GlyphEntry);
/// Faces referenced by the glyph cache, one reference each, so a face's address is not
/// reused by another while its glyphs are cached.
pub const Faces = std.AutoHashMapUnmanaged(usize, *Com);

/// What a `draw` call needs and what it collects. Lives on the caller's stack.
pub const Collector = struct {
    factory: *Com,
    gpa: Allocator,
    arena: Allocator,
    atlas: *text.Atlas,
    cache: *Cache,
    faces: *Faces,
    scale: f32,
    coverage: api.Coverage,
    max_atlas: u16,
    glyphs: std.ArrayList(text.Glyph) = .empty,
    failed: ?anyerror = null,

    const Pen = struct { x: f32, y: f32 };

    fn add(c: *Collector, pen: Pen, g: u16, run: *const api.GlyphRun) !void {
        const x_px = pen.x * c.scale;
        const base_x = @floor(x_px);
        const phase: u2 = @intFromFloat(@min(3, @floor((x_px - base_x) * 4)));
        const key: GlyphKey = .{
            .face = @intFromPtr(run.face),
            .glyph = g,
            .em_px = @bitCast(run.em_size * c.scale),
            .phase = phase,
            .coverage = c.coverage,
        };
        const e = c.cache.get(key) orelse try c.rasterize(key, g, run);
        const slot = e.slot orelse return;
        try c.glyphs.append(c.arena, .{
            .x = @as(i32, @intFromFloat(base_x)) + e.left,
            .y = @as(i32, @intFromFloat(@round(pen.y * c.scale))) + e.top,
            .slot = slot,
            .subpixel = key.coverage.texture() == .cleartype,
        });
    }

    fn rasterize(c: *Collector, key: GlyphKey, g: u16, run: *const api.GlyphRun) !GlyphEntry {
        const zero: f32 = 0;
        const one: api.GlyphRun = .{
            .face = run.face,
            .em_size = @bitCast(key.em_px),
            .count = 1,
            .indices = @ptrCast(&g),
            .advances = @ptrCast(&zero),
            .offsets = null,
            .sideways = run.sideways,
            .bidi_level = run.bidi_level,
        };
        const phase_px = @as(f32, @floatFromInt(key.phase)) / 4;
        const analysis = try c.factory.createGlyphRunAnalysis(&one, phase_px, key.coverage);
        defer analysis.release();
        const texture_type = key.coverage.texture();
        const b = try analysis.alphaTextureBounds(texture_type);
        var entry: GlyphEntry = .{ .slot = null };
        if (b.right > b.left and b.bottom > b.top) {
            const channels: usize = if (texture_type == .cleartype) 3 else 1;
            const w = @as(usize, @intCast(b.right - b.left)) * channels;
            const h: usize = @intCast(b.bottom - b.top);
            if (w >= c.max_atlas or h >= c.max_atlas) return entry;
            const pixels = try c.arena.alloc(u8, w * h);
            try analysis.createAlphaTexture(texture_type, &b, pixels);
            if (key.coverage == .bgr) {
                for (0..pixels.len / 3) |i| std.mem.swap(u8, &pixels[i * 3], &pixels[i * 3 + 2]);
            }
            const slot = try c.reserve(@intCast(w), @intCast(h));
            for (0..h) |y| @memcpy(c.atlas.row(slot, @intCast(y)), pixels[y * w ..][0..w]);
            c.atlas.markDirty(slot);
            entry = .{ .slot = slot, .left = b.left, .top = b.top };
        }
        const gop = try c.faces.getOrPut(c.gpa, key.face);
        if (!gop.found_existing) {
            run.face.addRef();
            gop.value_ptr.* = run.face;
        }
        try c.cache.put(c.gpa, key, entry);
        return entry;
    }

    /// A slot, growing the atlas when full; past its largest size, `error.AtlasFull` after a
    /// reset that also empties the cache.
    fn reserve(c: *Collector, w: u16, h: u16) !text.Slot {
        while (true) {
            if (c.atlas.reserve(w, h)) |s| return s else |_| {}
            if (!try c.atlas.grow(c.gpa, c.max_atlas)) {
                c.atlas.reset();
                c.cache.clearRetainingCapacity();
                return error.AtlasFull;
            }
        }
    }
};

pub const Renderer = extern struct {
    vtable: *const [10]*const anyopaque = &methods,

    pub const instance: Renderer = .{};

    const methods: [10]*const anyopaque = .{
        @ptrCast(&queryInterface),
        @ptrCast(&addRef),
        @ptrCast(&release),
        @ptrCast(&isPixelSnappingDisabled),
        @ptrCast(&getCurrentTransform),
        @ptrCast(&getPixelsPerDip),
        @ptrCast(&drawGlyphRun),
        @ptrCast(&drawDecoration),
        @ptrCast(&drawDecoration),
        @ptrCast(&drawInlineObject),
    };

    const HRESULT = api.HRESULT;

    fn queryInterface(
        self: *Renderer,
        iid: *const api.Guid,
        out: *?*anyopaque,
    ) callconv(.winapi) HRESULT {
        const ok = std.meta.eql(iid.*, api.iid_unknown) or
            std.meta.eql(iid.*, api.iid_pixel_snapping) or
            std.meta.eql(iid.*, api.iid_text_renderer);
        out.* = if (ok) self else null;
        return if (ok) api.s_ok else api.e_nointerface;
    }

    fn addRef(_: *Renderer) callconv(.winapi) u32 {
        return 1;
    }

    fn release(_: *Renderer) callconv(.winapi) u32 {
        return 1;
    }

    fn isPixelSnappingDisabled(_: *Renderer, _: ?*anyopaque, out: *i32) callconv(.winapi) HRESULT {
        out.* = 0;
        return api.s_ok;
    }

    fn getCurrentTransform(_: *Renderer, _: ?*anyopaque, m: *api.Matrix) callconv(.winapi) HRESULT {
        m.* = .{ .m11 = 1, .m12 = 0, .m21 = 0, .m22 = 1, .dx = 0, .dy = 0 };
        return api.s_ok;
    }

    fn getPixelsPerDip(_: *Renderer, ctx: ?*anyopaque, out: *f32) callconv(.winapi) HRESULT {
        const c: *Collector = @ptrCast(@alignCast(ctx.?));
        out.* = c.scale;
        return api.s_ok;
    }

    fn drawGlyphRun(
        _: *Renderer,
        ctx: ?*anyopaque,
        x: f32,
        y: f32,
        _: u32,
        run: *const api.GlyphRun,
        _: ?*const anyopaque,
        _: ?*Com,
    ) callconv(.winapi) HRESULT {
        const c: *Collector = @ptrCast(@alignCast(ctx.?));
        const rtl = run.bidi_level & 1 == 1;
        var pen = x;
        for (0..run.count) |i| {
            const adv = if (run.advances) |a| a[i] else 0;
            if (rtl) pen -= adv;
            var at: Collector.Pen = .{ .x = pen, .y = y };
            if (run.offsets) |o| {
                at.x += if (rtl) -o[i].advance else o[i].advance;
                at.y -= o[i].ascender;
            }
            c.add(at, run.indices[i], run) catch |err| {
                c.failed = err;
                return api.e_fail;
            };
            if (!rtl) pen += adv;
        }
        return api.s_ok;
    }

    fn drawDecoration(
        _: *Renderer,
        _: ?*anyopaque,
        _: f32,
        _: f32,
        _: *const anyopaque,
        _: ?*Com,
    ) callconv(.winapi) HRESULT {
        return api.s_ok;
    }

    fn drawInlineObject(
        _: *Renderer,
        _: ?*anyopaque,
        _: f32,
        _: f32,
        _: *Com,
        _: i32,
        _: i32,
        _: ?*Com,
    ) callconv(.winapi) HRESULT {
        return api.s_ok;
    }
};
