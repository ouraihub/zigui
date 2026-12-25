//! The DirectWrite methods zigui calls, by vtable slot. Slots, structs and constants follow
//! `dwrite.h`, `dwrite_1.h`, and `dwrite_2.h` from Zig's mingw-w64 headers.
//! Every call returns `error.DirectWrite` on a failed HRESULT; `last_hresult` keeps the code
//! for the log.
const std = @import("std");

pub const HRESULT = i32;
pub const Guid = extern struct { a: u32, b: u16, c: u16, d: [8]u8 };

pub const iid_factory: Guid = .{
    .a = 0xb859ee5a,
    .b = 0xd838,
    .c = 0x4b5b,
    .d = .{ 0xa2, 0xe8, 0x1a, 0xdc, 0x7d, 0x93, 0xdb, 0x48 },
};
const iid_factory2: Guid = .{
    .a = 0x0439fc60,
    .b = 0xca44,
    .c = 0x4994,
    .d = .{ 0x8d, 0xee, 0x3a, 0x9a, 0xf7, 0xb7, 0x32, 0xec },
};
const iid_text_layout2: Guid = .{
    .a = 0x1093c18f,
    .b = 0x8d5e,
    .c = 0x43f0,
    .d = .{ 0xb0, 0x64, 0x09, 0x17, 0x31, 0x1b, 0x52, 0x5e },
};
pub const iid_unknown: Guid = .{
    .a = 0,
    .b = 0,
    .c = 0,
    .d = .{ 0xc0, 0, 0, 0, 0, 0, 0, 0x46 },
};
pub const iid_pixel_snapping: Guid = .{
    .a = 0xeaf3a2da,
    .b = 0xecf4,
    .c = 0x4d24,
    .d = .{ 0xb6, 0x44, 0xb3, 0x4f, 0x68, 0x42, 0x02, 0x4b },
};
pub const iid_text_renderer: Guid = .{
    .a = 0xef8a8135,
    .b = 0x5cc6,
    .c = 0x45fe,
    .d = .{ 0x88, 0x25, 0xc5, 0xa0, 0x72, 0x4e, 0xb8, 0x19 },
};

pub const s_ok: HRESULT = 0;
pub const e_fail: HRESULT = @bitCast(@as(u32, 0x80004005));
pub const e_nointerface: HRESULT = @bitCast(@as(u32, 0x80004002));
const e_not_sufficient_buffer: HRESULT = @bitCast(@as(u32, 0x8007007A));

pub const word_wrapping_no_wrap: u32 = 1;
pub const line_spacing_uniform: u32 = 1;
const rendering_mode_aliased: u32 = 1;
const rendering_mode_natural_symmetric: u32 = 5;
const measuring_mode_natural: u32 = 0;
const grid_fit_enabled: u32 = 2;

/// Grayscale also uses the single-byte (historically ALIASED_1x1) texture.
pub const TextureType = enum(u32) { single = 0, cleartype = 1 };
const font_style_normal: u32 = 0;
const font_style_italic: u32 = 2;
const font_stretch_normal: u32 = 5;

pub const Error = error{DirectWrite};
pub const ListError = Error || error{OutOfMemory};

/// The last failed HRESULT, for the log. Written on the UI thread only.
pub var last_hresult: u32 = 0;

fn check(hr: HRESULT) Error!void {
    if (hr >= 0) return;
    last_hresult = @bitCast(hr);
    return error.DirectWrite;
}

pub const Rect = extern struct { left: i32, top: i32, right: i32, bottom: i32 };
pub const Matrix = extern struct { m11: f32, m12: f32, m21: f32, m22: f32, dx: f32, dy: f32 };
pub const GlyphOffset = extern struct { advance: f32, ascender: f32 };
const UnicodeRange = extern struct { first: u32, last: u32 };

pub const GlyphRun = extern struct {
    face: *Com,
    em_size: f32,
    count: u32,
    indices: [*]const u16,
    advances: ?[*]const f32,
    offsets: ?[*]const GlyphOffset,
    sideways: i32,
    bidi_level: u32,
};

pub const LineMetrics = extern struct {
    length: u32,
    trailing_whitespace: u32,
    newline: u32,
    height: f32,
    baseline: f32,
    trimmed: i32,
};

pub const TextMetrics = extern struct {
    left: f32,
    top: f32,
    width: f32,
    width_with_trailing_whitespace: f32,
    height: f32,
    layout_width: f32,
    layout_height: f32,
    max_bidi_depth: u32,
    line_count: u32,
};

pub const ClusterMetrics = extern struct {
    width: f32,
    length: u16,
    flags: u16,
};

extern "dwrite" fn DWriteCreateFactory(u32, *const Guid, *?*Com) callconv(.winapi) HRESULT;
extern "user32" fn SystemParametersInfoW(u32, u32, *anyopaque, u32) callconv(.winapi) i32;

pub const Coverage = enum(u2) {
    grayscale,
    aliased,
    rgb,
    bgr,

    pub fn texture(c: Coverage) TextureType {
        return if (c == .rgb or c == .bgr) .cleartype else .single;
    }
};

pub fn systemCoverage(force_subpixel: bool) Coverage {
    if (!force_subpixel) {
        var smooth: i32 = undefined;
        if (SystemParametersInfoW(0x004a, 0, &smooth, 0) != 0 and smooth == 0) return .aliased;
        var smoothing_type: u32 = undefined;
        if (SystemParametersInfoW(0x200a, 0, &smoothing_type, 0) == 0 or smoothing_type != 2) return .grayscale;
    }
    var orientation: u32 = undefined;
    // SPI_GETFONTSMOOTHINGORIENTATION: 0 = BGR, 1 = RGB.
    return if (SystemParametersInfoW(0x2012, 0, &orientation, 0) != 0 and orientation == 0) .bgr else .rgb;
}

pub fn createFactory() Error!*Com {
    var out: ?*Com = null;
    try check(DWriteCreateFactory(0, &iid_factory, &out)); // shared factory
    return out orelse error.DirectWrite;
}

/// Any COM object: a pointer to its vtable.
pub const Com = extern struct {
    vtable: [*]const *const anyopaque,

    fn slot(self: *Com, comptime index: usize, comptime F: type) F {
        return @ptrCast(@alignCast(self.vtable[index]));
    }

    pub fn addRef(self: *Com) void {
        _ = self.slot(1, *const fn (*Com) callconv(.winapi) u32)(self);
    }

    pub fn release(self: *Com) void {
        _ = self.slot(2, *const fn (*Com) callconv(.winapi) u32)(self);
    }

    fn queryInterface(self: *Com, iid: *const Guid) Error!*Com {
        const F = *const fn (*Com, *const Guid, *?*Com) callconv(.winapi) HRESULT;
        var out: ?*Com = null;
        try check(self.slot(0, F)(self, iid, &out));
        return out orelse error.DirectWrite;
    }

    fn getObject(self: *Com, comptime index: usize) Error!*Com {
        const F = *const fn (*Com, *?*Com) callconv(.winapi) HRESULT;
        var out: ?*Com = null;
        try check(self.slot(index, F)(self, &out));
        return out orelse error.DirectWrite;
    }

    // IDWriteFactory

    pub fn systemFontCollection(f: *Com) Error!*Com {
        const F = *const fn (*Com, *?*Com, i32) callconv(.winapi) HRESULT;
        var out: ?*Com = null;
        try check(f.slot(3, F)(f, &out, 0));
        return out orelse error.DirectWrite;
    }

    pub fn factory2(f: *Com) Error!*Com {
        return f.queryInterface(&iid_factory2);
    }

    pub fn createTextFormat(
        f: *Com,
        family: [*:0]const u16,
        weight: u32,
        italic: bool,
        size: f32,
        locale: [*:0]const u16,
    ) Error!*Com {
        const F = *const fn (
            *Com,
            [*:0]const u16,
            ?*Com,
            u32,
            u32,
            u32,
            f32,
            [*:0]const u16,
            *?*Com,
        ) callconv(.winapi) HRESULT;
        var out: ?*Com = null;
        try check(f.slot(15, F)(
            f,
            family,
            null,
            weight,
            if (italic) font_style_italic else font_style_normal,
            font_stretch_normal,
            size,
            locale,
            &out,
        ));
        return out orelse error.DirectWrite;
    }
    pub fn createTypography(f: *Com) Error!*Com {
        const F = *const fn (*Com, *?*Com) callconv(.winapi) HRESULT;
        var out: ?*Com = null;
        try check(f.slot(16, F)(f, &out));
        return out orelse error.DirectWrite;
    }

    pub fn addFontFeature(t: *Com, tag: u32, value: u32) Error!void {
        const F = *const fn (*Com, extern struct { name_tag: u32, parameter: u32 }) callconv(.winapi) HRESULT;
        try check(t.slot(3, F)(t, .{ .name_tag = tag, .parameter = value }));
    }

    pub fn createTextLayout(f: *Com, str: []const u16, format: *Com, w: f32, h: f32) Error!*Com {
        const F = *const fn (
            *Com,
            [*]const u16,
            u32,
            *Com,
            f32,
            f32,
            *?*Com,
        ) callconv(.winapi) HRESULT;
        var out: ?*Com = null;
        try check(f.slot(18, F)(f, str.ptr, @intCast(str.len), format, w, h, &out));
        return out orelse error.DirectWrite;
    }

    /// IDWriteFactory2, slot 30. The caller supplies an em size and origin in physical pixels.
    pub fn createGlyphRunAnalysis(f: *Com, run: *const GlyphRun, x: f32, coverage: Coverage) Error!*Com {
        const F = *const fn (*Com, *const GlyphRun, ?*const Matrix, u32, u32, u32, u32, f32, f32, *?*Com) callconv(.winapi) HRESULT;
        var out: ?*Com = null;
        try check(f.slot(30, F)(
            f,
            run,
            null,
            if (coverage == .aliased) rendering_mode_aliased else rendering_mode_natural_symmetric,
            measuring_mode_natural,
            grid_fit_enabled,
            if (coverage.texture() == .cleartype) 0 else 1, // CLEARTYPE or GRAYSCALE
            x,
            0,
            &out,
        ));
        return out orelse error.DirectWrite;
    }

    // IDWriteFontCollection / IDWriteFontFamily / IDWriteLocalizedStrings

    pub fn fontFamilyCount(c: *Com) u32 {
        return c.slot(3, *const fn (*Com) callconv(.winapi) u32)(c);
    }

    pub fn fontFamily(c: *Com, index: u32) Error!*Com {
        const F = *const fn (*Com, u32, *?*Com) callconv(.winapi) HRESULT;
        var out: ?*Com = null;
        try check(c.slot(4, F)(c, index, &out));
        return out orelse error.DirectWrite;
    }

    pub fn hasFamily(c: *Com, name: [*:0]const u16) Error!bool {
        return (try c.findName(5, name)) != null;
    }

    pub fn familyNames(f: *Com) Error!*Com {
        return f.getObject(6);
    }

    pub fn localizedName(s: *Com, a: std.mem.Allocator, buf: *std.ArrayList(u16), locale: [*:0]const u16) ListError![]const u16 {
        const index = (try s.findName(4, locale)) orelse 0;
        const Len = *const fn (*Com, u32, *u32) callconv(.winapi) HRESULT;
        var len: u32 = 0;
        try check(s.slot(7, Len)(s, index, &len));
        try buf.resize(a, @as(usize, len) + 1);
        const Copy = *const fn (*Com, u32, [*]u16, u32) callconv(.winapi) HRESULT;
        try check(s.slot(8, Copy)(s, index, buf.items.ptr, len + 1));
        return buf.items[0..len];
    }

    fn findName(c: *Com, comptime index: usize, name: [*:0]const u16) Error!?u32 {
        const F = *const fn (*Com, [*:0]const u16, *u32, *i32) callconv(.winapi) HRESULT;
        var found: u32 = 0;
        var exists: i32 = 0;
        try check(c.slot(index, F)(c, name, &found, &exists));
        return if (exists != 0) found else null;
    }

    // IDWriteFactory2 / IDWriteFontFallbackBuilder / IDWriteTextLayout2

    pub fn orderedFallback(f: *Com, c: *Com, families: []const [*:0]const u16) Error!*Com {
        const f2 = try f.queryInterface(&iid_factory2);
        defer f2.release();
        const system = try f2.getObject(26); // GetSystemFontFallback
        defer system.release();
        const builder = try f2.getObject(27); // CreateFontFallbackBuilder
        defer builder.release();
        const AddMapping = *const fn (
            *Com,
            *const UnicodeRange,
            u32,
            [*]const [*:0]const u16,
            u32,
            ?*Com,
            ?[*:0]const u16,
            ?[*:0]const u16,
            f32,
        ) callconv(.winapi) HRESULT;
        // Try the configured list on every missing glyph; then continue with system rules.
        const unicode: UnicodeRange = .{ .first = 0, .last = 0x10ffff };
        try check(builder.slot(3, AddMapping)(builder, &unicode, 1, families.ptr, @intCast(families.len), c, null, null, 1));
        const AddMappings = *const fn (*Com, *Com) callconv(.winapi) HRESULT;
        try check(builder.slot(4, AddMappings)(builder, system));
        return builder.getObject(5); // CreateFontFallback
    }

    pub fn setFontFallback(l: *Com, fallback: *Com) Error!void {
        const l2 = try l.queryInterface(&iid_text_layout2);
        defer l2.release();
        const F = *const fn (*Com, *Com) callconv(.winapi) HRESULT;
        try check(l2.slot(78, F)(l2, fallback));
    }

    // IDWriteTextFormat (and IDWriteTextLayout, which inherits it)

    pub fn setWordWrapping(t: *Com, mode: u32) Error!void {
        try check(t.slot(5, *const fn (*Com, u32) callconv(.winapi) HRESULT)(t, mode));
    }

    pub fn setIncrementalTabStop(t: *Com, distance: f32) Error!void {
        try check(t.slot(8, *const fn (*Com, f32) callconv(.winapi) HRESULT)(t, distance));
    }

    pub fn setLineSpacing(t: *Com, method: u32, spacing: f32, baseline: f32) Error!void {
        const F = *const fn (*Com, u32, f32, f32) callconv(.winapi) HRESULT;
        try check(t.slot(10, F)(t, method, spacing, baseline));
    }
    pub fn setTypography(l: *Com, typography: *Com, length: u32) Error!void {
        const F = *const fn (*Com, *Com, extern struct { start_position: u32, length: u32 }) callconv(.winapi) HRESULT;
        try check(l.slot(40, F)(l, typography, .{ .start_position = 0, .length = length }));
    }

    // IDWriteTextLayout

    pub fn draw(l: *Com, context: *anyopaque, renderer: *anyopaque, x: f32, y: f32) Error!void {
        const F = *const fn (*Com, *anyopaque, *anyopaque, f32, f32) callconv(.winapi) HRESULT;
        try check(l.slot(58, F)(l, context, renderer, x, y));
    }

    pub fn lineMetrics(l: *Com, arena: std.mem.Allocator) ListError![]LineMetrics {
        const F = *const fn (*Com, ?[*]LineMetrics, u32, *u32) callconv(.winapi) HRESULT;
        return counted(LineMetrics, l, 59, F, arena);
    }

    pub fn metrics(l: *Com) Error!TextMetrics {
        var m: TextMetrics = undefined;
        try check(l.slot(60, *const fn (*Com, *TextMetrics) callconv(.winapi) HRESULT)(l, &m));
        return m;
    }

    pub fn clusterMetrics(l: *Com, arena: std.mem.Allocator) ListError![]ClusterMetrics {
        const F = *const fn (*Com, ?[*]ClusterMetrics, u32, *u32) callconv(.winapi) HRESULT;
        return counted(ClusterMetrics, l, 62, F, arena);
    }

    // IDWriteGlyphRunAnalysis

    pub fn alphaTextureBounds(a: *Com, texture_type: TextureType) Error!Rect {
        var r: Rect = undefined;
        const F = *const fn (*Com, TextureType, *Rect) callconv(.winapi) HRESULT;
        try check(a.slot(3, F)(a, texture_type, &r));
        return r;
    }

    pub fn createAlphaTexture(a: *Com, texture_type: TextureType, bounds: *const Rect, out: []u8) Error!void {
        const F = *const fn (*Com, TextureType, *const Rect, [*]u8, u32) callconv(.winapi) HRESULT;
        try check(a.slot(4, F)(a, texture_type, bounds, out.ptr, @intCast(out.len)));
    }
};

/// Calls a "fill this array" method twice: once for the count, once for the items.
fn counted(
    comptime T: type,
    obj: *Com,
    comptime index: usize,
    comptime F: type,
    arena: std.mem.Allocator,
) ListError![]T {
    var n: u32 = 0;
    const first = obj.slot(index, F)(obj, null, 0, &n);
    if (first != e_not_sufficient_buffer) try check(first);
    const items = try arena.alloc(T, n);
    if (n == 0) return items;
    try check(obj.slot(index, F)(obj, items.ptr, n, &n));
    return items[0..n];
}

comptime {
    std.debug.assert(@sizeOf(ClusterMetrics) == 8);
    std.debug.assert(@sizeOf(LineMetrics) == 24);
    std.debug.assert(@sizeOf(TextMetrics) == 36);
}
