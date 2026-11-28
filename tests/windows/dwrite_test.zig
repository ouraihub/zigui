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

test "an overlong line without wrapping stays one line" {
    var d = try system();
    defer d.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var long_buf: [400]u8 = undefined;
    @memset(&long_buf, 'x');
    const long: []const u8 = &long_buf;
    const lines = try d.system().wrap(arena.allocator(), long, .{ .size = 14 }, 50);
    try testing.expectEqual(@as(usize, 1), lines.len);
    try testing.expectEqual(@as(u32, @intCast(long.len)), lines[0].end);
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
        defer t.deinit();
        const z: u8 = 0;
        t.frame(ui.View.init(&z, Sample.view));
        var pm = try t.render(.white);
        defer pm.deinit(testing.allocator);
        try @import("native_snapshot.zig").expect(pm, if (scale == 1) "text_1x" else "text_2x");
    }
    _ = base;
    _ = options;
}
