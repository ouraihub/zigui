//! The DirectWrite text system: system fonts, fallback (CJK, emoji) by DirectWrite's own
//! font fallback, line breaking by `IDWriteTextLayout`, and glyph coverage in the shared atlas.
//! Results are cached by string, style and width (dwrite_cache.zig). UI thread only.
//! A failed DirectWrite call is logged with its HRESULT and the text degrades (estimated
//! widths, one line, no glyphs) instead of failing the frame.
const std = @import("std");
const Allocator = std.mem.Allocator;
const base = @import("zigui_base");
const text = @import("../../../text/system.zig");
const api = @import("dwrite_api.zig");
const glyphs = @import("dwrite_glyphs.zig");
const utf16 = @import("../system/utf16.zig");
const cache_mod = @import("dwrite_cache.zig");
const Com = api.Com;
const TextStyle = text.TextStyle;
const Cache = cache_mod.Cache;

pub const Options = struct {
    log: base.Logger = .disabled,
    /// The atlas starts this size and doubles up to `max_atlas`; past that it resets.
    atlas_side: u16 = 512,
    max_atlas: u16 = 4096,
    /// Laid-out strings kept; past this the cache starts over.
    max_cached: u32 = 4096,
};

/// Line height and baseline, in ems: uniform, so a line's height never depends on which
/// fallback font its characters came from.
pub const line_height_em: f32 = 1.35;
const baseline_em: f32 = 1.05;
/// Width given to a layout that must not wrap.
const unbounded: f32 = 1e6;
const no_limit = std.math.maxInt(u32);

pub const InitError = api.Error || Allocator.Error;
const Fail = api.Error || Allocator.Error;
const FormatKey = struct { size_bits: u32, weight: u16, italic: bool, mono: bool };

pub const DirectWriteText = struct {
    gpa: Allocator,
    log: base.Logger,
    factory: *Com,
    factory2: *Com,
    coverage: api.Coverage,
    atlas_store: text.Atlas,
    max_atlas: u16,
    /// Scratch for one call: UTF-16, metrics, lookup keys.
    tmp: std.heap.ArenaAllocator,
    formats: std.AutoHashMapUnmanaged(FormatKey, *Com) = .empty,
    glyph_cache: glyphs.Cache = .empty,
    faces: glyphs.Faces = .empty,
    cache: Cache,

    pub fn init(gpa: Allocator, opts: Options) InitError!DirectWriteText {
        const factory = try api.createFactory();
        errdefer factory.release();
        const factory2 = try factory.factory2();
        errdefer factory2.release();
        return .{
            .gpa = gpa,
            .log = opts.log,
            .factory = factory,
            .factory2 = factory2,
            .coverage = api.systemCoverage(false),
            .atlas_store = try text.Atlas.init(gpa, opts.atlas_side, opts.atlas_side),
            .max_atlas = opts.max_atlas,
            .tmp = .init(gpa),
            .cache = .{ .gpa = gpa, .max = opts.max_cached },
        };
    }

    pub fn deinit(d: *DirectWriteText) void {
        var it = d.formats.valueIterator();
        while (it.next()) |f| f.*.release();
        d.formats.deinit(d.gpa);
        var faces = d.faces.valueIterator();
        while (faces.next()) |f| f.*.release();
        d.faces.deinit(d.gpa);
        d.cache.deinit();
        d.glyph_cache.deinit(d.gpa);
        d.atlas_store.deinit(d.gpa);
        d.tmp.deinit();
        d.factory2.release();
        d.factory.release();
        d.* = undefined;
    }

    /// One UTF-8 name per installed family (en-US when present), sorted with no duplicates.
    /// Both the slice and names belong to `a`, typically a caller-owned arena.
    pub fn fontFamilies(d: *DirectWriteText, a: Allocator) ![]const []const u8 {
        const collection = try d.factory.systemFontCollection();
        defer collection.release();
        const names = try a.alloc([]const u8, collection.fontFamilyCount());
        errdefer a.free(names);
        var n: usize = 0;
        errdefer for (names[0..n]) |name| a.free(name);
        var wide: std.ArrayList(u16) = .empty;
        defer wide.deinit(d.gpa);

        for (names, 0..) |*name, i| {
            const family = try collection.fontFamily(@intCast(i));
            defer family.release();
            const localized = try family.familyNames();
            defer localized.release();
            const name_wide = try localized.localizedName(d.gpa, &wide, std.unicode.utf8ToUtf16LeStringLiteral("en-us"));
            name.* = try std.unicode.utf16LeToUtf8Alloc(a, name_wide);
            n += 1;
        }
        std.mem.sortUnstable([]const u8, names, {}, familyLessThan);
        n = 0;
        for (names) |name| {
            if (n > 0 and std.mem.eql(u8, names[n - 1], name)) {
                a.free(name);
            } else {
                names[n] = name;
                n += 1;
            }
        }
        return if (n == names.len) names else try a.realloc(names, n);
    }

    pub fn system(d: *DirectWriteText) text.TextSystem {
        return .{ .ptr = d, .vtable = &vtable };
    }

    const vtable: text.TextSystem.VTable = .{
        .lineHeight = lineHeight,
        .width = width,
        .wrap = wrap,
        .shapeLine = shapeLine,
        .atlas = atlas,
        .setRenderingMode = setRenderingMode,
    };

    fn self(p: *anyopaque) *DirectWriteText {
        return @ptrCast(@alignCast(p));
    }

    fn lineHeight(_: *anyopaque, style: TextStyle) f32 {
        return style.size * line_height_em;
    }

    fn atlas(p: *anyopaque) *const text.Atlas {
        return &self(p).atlas_store;
    }

    fn setRenderingMode(p: *anyopaque, mode: text.RenderingMode) void {
        self(p).coverage = switch (mode) {
            .platform_default => api.systemCoverage(false),
            .subpixel => api.systemCoverage(true),
            .grayscale => .grayscale,
        };
    }

    fn width(p: *anyopaque, str: []const u8, style: TextStyle) f32 {
        const d = self(p);
        _ = d.tmp.reset(.retain_capacity);
        const k = Cache.key(d.tmp.allocator(), .width, style, 0, str, .grayscale) catch
            return estimate(str, style);
        if (d.cache.find(k)) |v| return v.width;
        const w = d.measure(str, style) catch {
            d.failed("width");
            return estimate(str, style);
        };
        d.cache.store(k, .{ .width = w }) catch {};
        return w;
    }

    fn wrap(
        p: *anyopaque,
        arena: Allocator,
        str: []const u8,
        style: TextStyle,
        max_w: f32,
    ) Allocator.Error![]text.Line {
        const d = self(p);
        _ = d.tmp.reset(.retain_capacity);
        // Widths an eighth of a point apart wrap the same: one cache entry for them.
        const eighths: u32 = if (max_w >= unbounded)
            no_limit
        else
            @intFromFloat(@max(0, @round(max_w * 8)));
        const k = try Cache.key(d.tmp.allocator(), .lines, style, eighths, str, .grayscale);
        if (d.cache.find(k)) |v| return arena.dupe(text.Line, v.lines);
        const w = if (eighths == no_limit) unbounded else @as(f32, @floatFromInt(eighths)) / 8;
        const lines = d.lineBreaks(str, style, w) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.DirectWrite => {
                d.failed("wrap");
                const one = try arena.alloc(text.Line, 1);
                one[0] = .{ .start = 0, .end = @intCast(str.len), .width = estimate(str, style) };
                return one;
            },
        };
        try d.cache.store(k, .{ .lines = try d.gpa.dupe(text.Line, lines) });
        return arena.dupe(text.Line, lines);
    }

    fn shapeLine(
        p: *anyopaque,
        arena: Allocator,
        str: []const u8,
        style: TextStyle,
        scale: f32,
    ) text.Atlas.Error![]text.Glyph {
        const d = self(p);
        _ = d.tmp.reset(.retain_capacity);
        const k = try Cache.key(d.tmp.allocator(), .glyphs, style, @bitCast(scale), str, d.coverage);
        if (d.cache.find(k)) |v| return arena.dupe(text.Glyph, v.glyphs);
        var col: glyphs.Collector = .{
            .factory = d.factory2,
            .gpa = d.gpa,
            .arena = d.tmp.allocator(),
            .atlas = &d.atlas_store,
            .cache = &d.glyph_cache,
            .faces = &d.faces,
            .scale = scale,
            .coverage = d.coverage,
            .max_atlas = d.max_atlas,
        };
        const drawn = d.drawLine(&col, str, style);
        // A callback's failure may or may not surface as draw's HRESULT: check both.
        if (col.failed) |f| switch (f) {
            error.AtlasFull => {
                // Cached glyph lists point at slots of the atlas that just reset.
                d.cache.clear();
                return error.AtlasFull;
            },
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                d.failed("shape");
                return &.{};
            },
        };
        drawn catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            d.failed("shape");
            return &.{};
        };
        try d.cache.store(k, .{ .glyphs = try d.gpa.dupe(text.Glyph, col.glyphs.items) });
        return arena.dupe(text.Glyph, col.glyphs.items);
    }

    fn drawLine(
        d: *DirectWriteText,
        col: *glyphs.Collector,
        str: []const u8,
        style: TextStyle,
    ) Fail!void {
        const u = try utf16.convert(d.tmp.allocator(), str);
        const l = try d.layoutOf(u.units, style, unbounded);
        defer l.release();
        try l.draw(col, @ptrCast(@constCast(&glyphs.Renderer.instance)), 0, 0);
    }

    fn measure(d: *DirectWriteText, str: []const u8, style: TextStyle) Fail!f32 {
        const u = try utf16.convert(d.tmp.allocator(), str);
        const l = try d.layoutOf(u.units, style, unbounded);
        defer l.release();
        return (try l.metrics()).width_with_trailing_whitespace;
    }

    /// Lines in `tmp`: byte ranges without trailing spaces or the line break, and widths.
    fn lineBreaks(
        d: *DirectWriteText,
        str: []const u8,
        style: TextStyle,
        max_w: f32,
    ) Fail![]text.Line {
        const a = d.tmp.allocator();
        const u = try utf16.convert(a, str);
        const l = try d.layoutOf(u.units, style, max_w);
        defer l.release();
        const lm = try l.lineMetrics(a);
        const cm = try l.clusterMetrics(a);
        const out = try a.alloc(text.Line, lm.len);
        var unit: u32 = 0;
        var ci: usize = 0;
        for (lm, out) |m, *o| {
            const visible = m.length - m.trailing_whitespace;
            var w: f32 = 0;
            var used: u32 = 0;
            while (ci < cm.len and used < m.length) : (ci += 1) {
                if (used < visible) w += cm[ci].width;
                used += cm[ci].length;
            }
            o.* = .{ .start = u.byteAt(unit), .end = u.byteAt(unit + visible), .width = w };
            unit += m.length;
        }
        return out;
    }

    fn layoutOf(d: *DirectWriteText, units: []const u16, style: TextStyle, max_w: f32) Fail!*Com {
        const collection = if (style.font.family != null or style.font.fallbacks.len != 0)
            try d.factory.systemFontCollection()
        else
            null;
        defer if (collection) |c| c.release();

        const family = if (style.font.family) |name| try d.installedName(collection.?, name) else null;
        // Custom formats live only for this layout; callers can discard their font names.
        const fmt = if (family) |name| try d.createFormat(style, name) else try d.defaultFormat(style);
        defer if (family != null) fmt.release();
        const l = try d.factory.createTextLayout(units, fmt, max_w, unbounded);
        errdefer l.release();
        if (style.tab_stop > 0 and std.mem.indexOfScalar(u16, units, '\t') != null) try l.setIncrementalTabStop(style.tab_stop);
        if (!style.wrap or max_w >= unbounded) try l.setWordWrapping(api.word_wrapping_no_wrap);
        if (style.font.fallbacks.len != 0) try d.applyFallback(l, collection.?, style.font.fallbacks);
        if (style.font.features.len != 0) {
            const typography = try d.factory.createTypography();
            defer typography.release();
            for (style.font.features) |feature| {
                const tag = @as(u32, feature.tag[0]) | @as(u32, feature.tag[1]) << 8 |
                    @as(u32, feature.tag[2]) << 16 | @as(u32, feature.tag[3]) << 24;
                try typography.addFontFeature(tag, feature.value);
            }
            try l.setTypography(typography, @intCast(units.len));
        }
        return l;
    }

    fn installedName(d: *DirectWriteText, collection: *Com, name: []const u8) Fail!?[:0]const u16 {
        if (name.len == 0 or std.mem.indexOfScalar(u8, name, 0) != null) return null;
        const wide = std.unicode.utf8ToUtf16LeAllocZ(d.tmp.allocator(), name) catch |err| switch (err) {
            error.InvalidUtf8 => return null,
            error.OutOfMemory => return error.OutOfMemory,
        };
        return if (try collection.hasFamily(wide)) wide else null;
    }

    fn applyFallback(d: *DirectWriteText, layout: *Com, collection: *Com, names: []const []const u8) Fail!void {
        const families = try d.tmp.allocator().alloc([*:0]const u16, names.len);
        var n: usize = 0;
        for (names) |name| {
            if (try d.installedName(collection, name)) |wide| {
                families[n] = wide.ptr;
                n += 1;
            }
        }
        if (n == 0) return;
        const fallback = try d.factory.orderedFallback(collection, families[0..n]);
        defer fallback.release();
        try layout.setFontFallback(fallback);
    }

    fn defaultFormat(d: *DirectWriteText, style: TextStyle) Fail!*Com {
        const key: FormatKey = .{
            .size_bits = @bitCast(style.size),
            .weight = @backingInt(style.weight),
            .italic = style.italic,
            .mono = style.mono,
        };
        if (d.formats.get(key)) |f| return f;
        const family = if (style.mono)
            std.unicode.utf8ToUtf16LeStringLiteral("Consolas")
        else
            std.unicode.utf8ToUtf16LeStringLiteral("Segoe UI");
        const f = try d.createFormat(style, family);
        errdefer f.release();
        try d.formats.put(d.gpa, key, f);
        return f;
    }

    fn createFormat(d: *DirectWriteText, style: TextStyle, family: [*:0]const u16) Fail!*Com {
        const locale = std.unicode.utf8ToUtf16LeStringLiteral("zh-cn");
        const weight: u32 = @backingInt(style.weight);
        const f = try d.factory.createTextFormat(family, weight, style.italic, style.size, locale);
        errdefer f.release();
        const line = style.size * line_height_em;
        try f.setLineSpacing(api.line_spacing_uniform, line, style.size * baseline_em);
        return f;
    }

    fn failed(d: *DirectWriteText, comptime op: []const u8) void {
        d.log.err("ui.dwrite.call_failed", .{
            .op = base.log.safe(op),
            .hresult = api.last_hresult,
        });
    }
};

fn familyLessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// What a width is guessed to be when DirectWrite cannot say: half an em per byte.
fn estimate(str: []const u8, style: TextStyle) f32 {
    return @as(f32, @floatFromInt(str.len)) * style.size * 0.5;
}

test {
    _ = utf16;
    _ = cache_mod;
}
