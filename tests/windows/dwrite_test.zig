//! DirectWrite with the machine's own fonts (Segoe UI, Microsoft YaHei, Segoe UI Emoji by
//! fallback). Assertions are about structure (line counts, byte ranges, cache hits), not
//! exact widths, which vary with font versions. The picture baseline is local to a machine:
//! `zig build test-native` compares against `tests/snapshots/native/`, never in CI.
const std = @import("std");
const ui = @import("zigui_ui");
const base = @import("zigui_base");
const options = @import("test_options");
const testing = std.testing;
const DirectWriteText = ui.platform.DirectWriteText;

fn system() !DirectWriteText {
    return DirectWriteText.init(testing.allocator, .{});
}

fn requireFamilies(d: *DirectWriteText, a: std.mem.Allocator, required: []const []const u8) !void {
    const installed = try d.fontFamilies(a);
    for (required) |name| {
        for (installed) |family| {
            if (std.mem.eql(u8, family, name)) break;
        } else {
            std.debug.print("DirectWrite missing font: {s}\n", .{name});
            return @import("test_policy").missing("DirectWrite", "required font unavailable");
        }
    }
}

test "DirectWrite enumerates installed font families as sorted unique UTF-8" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const families = blk: {
        var d = try system();
        defer d.deinit();
        break :blk try d.fontFamilies(arena.allocator());
    };
    try testing.expect(families.len > 0);
    for (families, 0..) |family, i| {
        try testing.expect(family.len > 0 and std.unicode.utf8ValidateSlice(family));
        if (i > 0) try testing.expect(std.mem.lessThan(u8, families[i - 1], family));
    }
}

test "DirectWrite uses the primary family for width, wrapping and shaping" {
    var d = try system();
    defer d.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try requireFamilies(&d, a, &.{ "Segoe UI", "Consolas" });
    const t = d.system();
    const s = "iiii iiii";
    const default: ui.text_system.TextStyle = .{ .size = 24, .wrap = true };
    var family = "Consolas".*;
    var custom = default;
    custom.font.family = &family;
    const default_width = t.width(s, default);
    const custom_width = t.width(s, custom);
    try testing.expect(custom_width > default_width + 1);
    @memset(&family, 'x');
    const hits = d.cache.hits;
    try testing.expectEqual(default_width, t.width(s, custom)); // Missing family uses the default.
    custom.font.family = "Consolas";
    try testing.expectEqual(custom_width, t.width(s, custom));
    try testing.expectEqual(hits + 1, d.cache.hits);

    const w = (default_width + custom_width) / 2;
    try testing.expectEqual(@as(usize, 1), (try t.wrap(a, s, default, w)).len);
    try testing.expectEqual(@as(usize, 2), (try t.wrap(a, s, custom, w)).len);
    const default_glyphs = try t.shapeLine(a, s, default, 1);
    const custom_glyphs = try t.shapeLine(a, s, custom, 1);
    try testing.expectEqual(@as(usize, 8), default_glyphs.len);
    try testing.expectEqual(default_glyphs.len, custom_glyphs.len);
    try testing.expect(custom_glyphs[7].x > default_glyphs[7].x);
}

test "DirectWrite uses italic face advances for width, wrapping and shaping" {
    var d = try system();
    defer d.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try requireFamilies(&d, a, &.{"Times New Roman"});
    const t = d.system();
    // Times New Roman's italic 'a' advances farther than its upright 'a'. A shear
    // applied after layout would leave both the line break and pen positions unchanged.
    const s = "aaaa aaaa";
    const regular: ui.text_system.TextStyle = .{
        .size = 32,
        .font = .{ .family = "Times New Roman" },
        .wrap = true,
    };
    var italic = regular;
    italic.italic = true;
    const regular_width = t.width(s, regular);
    const italic_width = t.width(s, italic);
    try testing.expect(italic_width > regular_width + 1);
    const limit = (regular_width + italic_width) / 2;
    try testing.expectEqual(@as(usize, 1), (try t.wrap(a, s, regular, limit)).len);
    const lines = try t.wrap(a, s, italic, limit);
    try testing.expectEqual(@as(usize, 2), lines.len);
    try testing.expectApproxEqAbs(t.width("aaaa", italic), lines[0].width, 0.01);
    const upright = try t.shapeLine(a, s, regular, 1);
    const slanted = try t.shapeLine(a, s, italic, 1);
    try testing.expectEqual(@as(usize, 8), upright.len);
    try testing.expectEqual(upright.len, slanted.len);
    try testing.expect(slanted[7].x - slanted[0].x > upright[7].x - upright[0].x);
}

test "DirectWrite caches regular and italic layouts separately and paints distinct ink" {
    var d = try system();
    defer d.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try requireFamilies(&d, a, &.{"Segoe UI"});
    const t = d.system();
    t.setRenderingMode(.grayscale);
    const styles = [_]ui.text_system.TextStyle{
        .{ .size = 32 },
        .{ .size = 32, .italic = true },
    };
    var glyphs: [2]ui.text_system.Glyph = undefined;
    var widths: [2]f32 = undefined;
    for (styles, 0..) |style, i| {
        widths[i] = t.width("a", style);
        const lines = try t.wrap(a, "a", style, 100);
        try testing.expectEqual(@as(usize, 1), lines.len);
        try testing.expectApproxEqAbs(widths[i], lines[0].width, 0.01);
        const shaped = try t.shapeLine(a, "a", style, 1);
        try testing.expectEqual(@as(usize, 1), shaped.len);
        glyphs[i] = shaped[0];
    }
    try testing.expectEqual(@as(u64, 6), d.cache.misses);
    // Equal advances are valid; compare coverage, not just atlas addresses.
    const regular = glyphs[0].slot;
    const italic = glyphs[1].slot;
    if (regular.w == italic.w and regular.h == italic.h) {
        const atlas = &d.atlas_store;
        for (0..regular.h) |y| {
            const row = atlas.row(regular, @intCast(y));
            if (!std.mem.eql(u8, row, atlas.row(italic, @intCast(y)))) break;
        } else return error.TestExpectedDifferentInk;
    }
    const generation = t.atlas().generation;
    for (styles, 0..) |style, i| {
        try testing.expectEqual(widths[i], t.width("a", style));
        const lines = try t.wrap(a, "a", style, 100);
        try testing.expectApproxEqAbs(widths[i], lines[0].width, 0.01);
        try testing.expectEqual(glyphs[i], (try t.shapeLine(a, "a", style, 1))[0]);
    }
    try testing.expectEqual(@as(u64, 6), d.cache.hits);
    try testing.expectEqual(generation, t.atlas().generation);
}

test "DirectWrite tries configured fallbacks in order and caches each order separately" {
    var d = try system();
    defer d.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try requireFamilies(&d, a, &.{ "Consolas", "Segoe UI Symbol", "Cambria Math" });
    const t = d.system();
    // Consolas lacks U+2121; both fallback faces have it with distinct advances.
    const s = "℡℡";
    const symbol: ui.text_system.TextStyle = .{ .size = 24, .font = .{ .family = "Segoe UI Symbol" } };
    var math = symbol;
    math.font.family = "Cambria Math";
    const symbol_width = t.width(s, symbol);
    const math_width = t.width(s, math);
    try testing.expect(math_width > symbol_width + 1);

    var fallbacks = [_][]const u8{ "zigui-test-nonexistent-family", "Segoe UI Symbol", "Cambria Math" };
    const fallback: ui.text_system.TextStyle = .{
        .size = 24,
        .font = .{ .family = "Consolas", .fallbacks = &fallbacks },
    };
    const hits = d.cache.hits;
    const misses = d.cache.misses;
    try testing.expectApproxEqAbs(symbol_width, t.width(s, fallback), 0.01);
    try testing.expectApproxEqAbs(symbol_width, (try t.wrap(a, s, fallback, 1000))[0].width, 0.01);
    const symbol_glyphs = try t.shapeLine(a, s, fallback, 1);
    std.mem.swap([]const u8, &fallbacks[1], &fallbacks[2]);
    try testing.expectApproxEqAbs(math_width, t.width(s, fallback), 0.01);
    try testing.expectApproxEqAbs(math_width, (try t.wrap(a, s, fallback, 1000))[0].width, 0.01);
    const math_glyphs = try t.shapeLine(a, s, fallback, 1);
    try testing.expectEqual(@as(usize, 2), symbol_glyphs.len);
    try testing.expectEqual(@as(usize, 2), math_glyphs.len);
    try testing.expect(math_glyphs[1].x - math_glyphs[0].x > symbol_glyphs[1].x - symbol_glyphs[0].x);
    try testing.expectEqual(misses + 6, d.cache.misses);

    std.mem.swap([]const u8, &fallbacks[1], &fallbacks[2]);
    try testing.expectApproxEqAbs(symbol_width, t.width(s, fallback), 0.01);
    try testing.expectApproxEqAbs(symbol_width, (try t.wrap(a, s, fallback, 1000))[0].width, 0.01);
    try testing.expectEqualSlices(ui.text_system.Glyph, symbol_glyphs, try t.shapeLine(a, s, fallback, 1));
    try testing.expectEqual(hits + 3, d.cache.hits);

    // Neither explicit fallback covers CJK. The appended system fallback still applies.
    const native: ui.text_system.TextStyle = .{ .size = fallback.size, .font = .{ .family = "Consolas" } };
    try testing.expectApproxEqAbs(t.width("中", native), t.width("中", fallback), 0.01);
}

test "Latin, CJK and emoji measure wider than nothing, and CJK wider than Latin" {
    var d = try system();
    defer d.deinit();
    const t = d.system();
    const latin = t.width("aaaa", .{ .size = 14 });
    const cjk = t.width("中文中文", .{ .size = 14 });
    const emoji = t.width("😀", .{ .size = 14 });
    try testing.expect(latin > 10 and latin < 40);
    try testing.expect(cjk > latin * 1.5);
    try testing.expect(emoji > 8);
}

test "DirectWrite measures different tab stops without sharing cached widths" {
    var d = try system();
    defer d.deinit();
    const t = d.system();
    var style: ui.text_system.TextStyle = .{ .mono = true };
    const space = t.width(" ", style);
    style.tab_stop = 2 * space;
    try testing.expectApproxEqAbs(3 * space, t.width("x\ty", style), 0.2);
    style.tab_stop = 4 * space;
    try testing.expectApproxEqAbs(5 * space, t.width("x\ty", style), 0.2);
}

test "wrapping breaks between words and between CJK characters, ranges in bytes" {
    var d = try system();
    defer d.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = d.system();
    const style: ui.text_system.TextStyle = .{ .size = 14, .wrap = true };
    const en = "hello world again";
    const one_word = t.width("hello world", style);
    const l1 = try t.wrap(a, en, style, one_word + 1);
    try testing.expectEqual(@as(usize, 2), l1.len);
    try testing.expectEqualStrings("hello world", en[l1[0].start..l1[0].end]);
    try testing.expectEqualStrings("again", en[l1[1].start..l1[1].end]);

    const zh = "你好世界你好世界";
    const two = t.width("你好", style);
    const l2 = try t.wrap(a, zh, style, two * 2 + 1);
    try testing.expectEqual(@as(usize, 2), l2.len);
    try testing.expectEqualStrings("你好世界", zh[l2[0].start..l2[0].end]);

    const nl = "ab\ncd";
    const l3 = try t.wrap(a, nl, style, 1000);
    try testing.expectEqual(@as(usize, 2), l3.len);
    try testing.expectEqualStrings("cd", nl[l3[1].start..l3[1].end]);
}

test "both text backends honor soft wrapping and preserve explicit UTF-8 line ranges" {
    var d = try system();
    defer d.deinit();
    var fake = try ui.FakeText.init(testing.allocator);
    defer fake.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const first = "你好世界你好世界你好世界";
    const second = "再见";
    const sample = first ++ "\n" ++ second;
    for ([_]ui.text_system.TextSystem{ d.system(), fake.system() }) |text_system| {
        var style: ui.text_system.TextStyle = .{ .size = 14 };
        const width = text_system.width(second, style) + 1;
        const explicit = try text_system.wrap(a, sample, style, width);
        try testing.expectEqual(@as(usize, 2), explicit.len);
        try testing.expectEqualStrings(first, sample[explicit[0].start..explicit[0].end]);
        try testing.expectEqual(@as(u32, first.len + 1), explicit[1].start);
        try testing.expectEqualStrings(second, sample[explicit[1].start..explicit[1].end]);

        style.wrap = true;
        const wrapped = try text_system.wrap(a, sample, style, width);
        try testing.expect(wrapped.len > explicit.len);
        var start: u32 = 0;
        for (wrapped[0 .. wrapped.len - 1]) |line| {
            try testing.expectEqual(start, line.start);
            try testing.expect(line.end > line.start and line.end <= first.len);
            try testing.expect(std.unicode.utf8ValidateSlice(sample[line.start..line.end]));
            start = line.end;
        }
        try testing.expectEqual(@as(u32, first.len), start);
        try testing.expectEqual(@as(u32, first.len + 1), wrapped[wrapped.len - 1].start);
        try testing.expectEqualStrings(second, sample[wrapped[wrapped.len - 1].start..wrapped[wrapped.len - 1].end]);
    }
}

test "glyphs: one per visible character, emoji from a fallback face, all in the atlas" {
    var d = try system();
    defer d.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const g = try d.system().shapeLine(arena.allocator(), "A 中😀", .{ .size = 16 }, 1);
    try testing.expectEqual(@as(usize, 3), g.len);
    const at = d.system().atlas();
    for (g) |x| {
        try testing.expect(x.slot.w > 0 and x.slot.h > 0);
        try testing.expect(x.slot.x + x.slot.w <= at.w and x.slot.y + x.slot.h <= at.h);
    }
    // Left to right, the emoji last.
    try testing.expect(g[0].x < g[1].x and g[1].x < g[2].x);
    try testing.expect(d.faces.count() >= 2);
}

test "Windows coverage mode changes painted pixels but not measured layout" {
    var d = try system();
    defer d.deinit();
    var theme: ui.Theme = .light;
    theme.font_size = 21;
    theme.text = .hex(0x000000);
    const Labels = struct {
        fn view(_: *const u8, c: *ui.Context) void {
            ui.text(c, "Smoothing", .{});
        }
    };
    var t = try ui.Tester.initWith(testing.allocator, d.system(), .{ .theme = theme, .scale = 1.25 });
    defer t.deinit();
    const dummy: u8 = 0;
    const view = ui.View.init(&dummy, Labels.view);

    t.ctx.theme.text_rendering = .grayscale;
    t.frame(view);
    const rect = try t.find("Smoothing");
    const prior_width = d.system().width("Smoothing", theme.textStyle(.{}));
    var gray = try t.render(.white);
    defer gray.deinit(testing.allocator);
    var some_gray_edge = false;
    for (gray.data) |p| {
        try testing.expect(!hasColor(p));
        some_gray_edge = some_gray_edge or (p != 0xffffffff and p != 0xff000000);
    }
    try testing.expect(some_gray_edge);

    t.ctx.theme.text_rendering = .subpixel;
    t.frame(view);
    try testing.expectEqual(rect, try t.find("Smoothing"));
    const hits = d.cache.hits;
    try testing.expectEqual(prior_width, d.system().width("Smoothing", theme.textStyle(.{})));
    try testing.expectEqual(hits + 1, d.cache.hits);
    var subpixel = try t.render(.white);
    defer subpixel.deinit(testing.allocator);
    var some_subpixel_edge = false;
    for (subpixel.data) |p| {
        try testing.expectEqual(@as(u32, 255), p >> 24);
        some_subpixel_edge = some_subpixel_edge or hasColor(p);
    }
    try testing.expect(some_subpixel_edge);

    var transparent = try t.render(ui.Color.white.withAlpha(0));
    defer transparent.deinit(testing.allocator);
    var some_translucent_edge = false;
    for (transparent.data) |p| {
        try testing.expect(!hasColor(p));
        const alpha = p >> 24;
        some_translucent_edge = some_translucent_edge or (alpha > 0 and alpha < 255);
    }
    try testing.expect(some_translucent_edge);

    const generation = d.system().atlas().generation;
    t.ctx.theme.text_rendering = .grayscale;
    t.frame(view);
    try testing.expectEqual(generation, d.system().atlas().generation);
}

fn hasColor(p: u32) bool {
    return p & 255 != (p >> 8) & 255 or p & 255 != (p >> 16) & 255;
}

test "10,000 repeated layouts are served from the cache" {
    var d = try system();
    defer d.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const t = d.system();
    const style: ui.text_system.TextStyle = .{ .size = 14, .wrap = true };
    _ = try t.wrap(arena.allocator(), "混排 mixed 文本 text", style, 80);
    const misses = d.cache.misses;
    for (0..10_000) |_| {
        _ = arena.reset(.retain_capacity);
        _ = try t.wrap(arena.allocator(), "混排 mixed 文本 text", style, 80);
    }
    try testing.expectEqual(misses, d.cache.misses);
    try testing.expect(d.cache.hits >= 10_000);
}

test "a full atlas grows, then resets, reports it, and works again" {
    var d = try DirectWriteText.init(testing.allocator, .{ .atlas_side = 64, .max_atlas = 128 });
    defer d.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const t = d.system();
    var resets: u32 = 0;
    var size: f32 = 20;
    while (size < 60) : (size += 4) {
        _ = arena.reset(.retain_capacity);
        _ = t.shapeLine(arena.allocator(), "汉字测试图集", .{ .size = size }, 1) catch |err| {
            try testing.expectEqual(error.AtlasFull, err);
            resets += 1;
            try testing.expectEqual(@as(usize, 0), d.glyph_cache.count());
        };
    }
    try testing.expect(resets > 0);
    try testing.expectEqual(@as(u16, 128), d.atlas_store.w);
    _ = arena.reset(.retain_capacity);
    const g = try t.shapeLine(arena.allocator(), "ok", .{ .size = 14 }, 1);
    try testing.expectEqual(@as(usize, 2), g.len);
}

const Sample = struct {
    fn view(_: *const u8, c: *ui.Context) void {
        const col = ui.div(c).column().sizeFull().p(8).gap(6).bg(c.theme.background);
        defer col.end();
        ui.text(c, "Hello 你好 混排 Mixed text", .{});
        const cut = ui.div(c).column().w(150);
        {
            defer cut.end();
            ui.text(c, "超长的一行文本会被截断并显示省略号 overflow", .{ .truncate = true });
        }
        ui.text(c, "Emoji 😀🎉 fallback", .{});
        ui.text(c, "粗体 Bold", .{ .weight = .bold, .size = 18 });
        const narrow = ui.div(c).column().w(150);
        defer narrow.end();
        ui.text(c, "一段较长的中文文本会在窄框中自动换行 and English words wrap too", .{
            .wrap = true,
        });
    }
};

test "native snapshot: mixed scripts, emoji, bold and wrapping at 1x and 2x" {
    inline for (.{ 1, 2 }) |scale| {
        var d = try system();
        defer d.deinit();
        var t = try ui.Tester.initWith(testing.allocator, d.system(), .{
            .size = .{ .w = 260, .h = 190 },
            .scale = scale,
        });
        t.ctx.theme.text_rendering = .grayscale;
        defer t.deinit();
        const z: u8 = 0;
        t.frame(ui.View.init(&z, Sample.view));
        var pm = try t.render(.white);
        defer pm.deinit(testing.allocator);
        const name = if (scale == 1) "text_gray_1x" else "text_gray_2x";
        try @import("native_snapshot.zig").expect(pm, name);
    }
    _ = base;
    _ = options;
}
