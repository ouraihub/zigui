//! Glyphs of a laid-out line: a text renderer DirectWrite calls back with each glyph run
//! (fallback fonts included), and the rasterizer that puts each glyph's coverage in the atlas
//! once per face, glyph, pixel size and quarter-pixel phase. Grayscale: ClearType's three
//! subpixels averaged, so the same bitmap works on any background and in the CPU renderer.
const std = @import("std");
const Allocator = std.mem.Allocator;
const api = @import("dwrite_api.zig");
const text = @import("../../text.zig");
const Com = api.Com;

pub const GlyphKey = struct {
    face: usize,
    glyph: u16,
    /// The em size in physical pixels, as bits.
    em_px: u32,
    /// Horizontal subpixel position, quarters of a pixel.
    phase: u2,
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
        };
        const e = c.cache.get(key) orelse try c.rasterize(key, g, run);
        const slot = e.slot orelse return;
        try c.glyphs.append(c.arena, .{
            .x = @as(i32, @intFromFloat(base_x)) + e.left,
            .y = @as(i32, @intFromFloat(@round(pen.y * c.scale))) + e.top,
            .slot = slot,
        });
    }

    fn rasterize(c: *Collector, key: GlyphKey, g: u16, run: *const api.GlyphRun) !GlyphEntry {
        const zero: f32 = 0;
        const one: api.GlyphRun = .{
            .face = run.face,
            .em_size = run.em_size,
            .count = 1,
            .indices = @ptrCast(&g),
            .advances = @ptrCast(&zero),
            .offsets = null,
            .sideways = run.sideways,
            .bidi_level = run.bidi_level,
        };
        const phase_dip = @as(f32, @floatFromInt(key.phase)) / 4 / c.scale;
        const analysis = try c.factory.createGlyphRunAnalysis(&one, c.scale, phase_dip, 0);
        defer analysis.release();
        const b = try analysis.alphaTextureBounds();
        var entry: GlyphEntry = .{ .slot = null };
        if (b.right > b.left and b.bottom > b.top) {
            const w: u16 = @intCast(b.right - b.left);
            const h: u16 = @intCast(b.bottom - b.top);
            const rgb = try c.arena.alloc(u8, @as(usize, w) * h * 3);
            try analysis.createAlphaTexture(&b, rgb);
            const slot = try c.reserve(w, h);
            for (0..h) |y| {
                const dst = c.atlas.row(slot, @intCast(y));
                const src = rgb[y * w * 3 ..][0 .. w * 3];
                for (dst, 0..) |*d, x| {
                    const sum = @as(u16, src[x * 3]) + src[x * 3 + 1] + src[x * 3 + 2];
                    d.* = @intCast((sum + 1) / 3);
                }
            }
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
