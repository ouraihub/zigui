//! A text system with no fonts, the same on every machine: a character is half the size wide
//! (a CJK character the whole size), a line 1.25 times the size high, and a glyph a solid
//! box. Layout and snapshot tests use it so their numbers and pixels never depend on fonts.
const std = @import("std");
const Allocator = std.mem.Allocator;
const text = @import("../text/system.zig");
const Atlas = text.Atlas;
const TextStyle = text.TextStyle;

pub const FakeText = struct {
    gpa: Allocator,
    atlas_store: Atlas,
    /// Box glyphs of one size share a bitmap: key is width << 16 | height, in pixels.
    slots: std.AutoHashMapUnmanaged(u32, text.Slot) = .empty,

    pub fn init(gpa: Allocator) Allocator.Error!FakeText {
        return .{ .gpa = gpa, .atlas_store = try Atlas.init(gpa, 256, 256) };
    }

    pub fn deinit(f: *FakeText) void {
        f.slots.deinit(f.gpa);
        f.atlas_store.deinit(f.gpa);
        f.* = undefined;
    }

    pub fn system(f: *FakeText) text.TextSystem {
        return .{ .ptr = f, .vtable = &vtable };
    }

    const vtable: text.TextSystem.VTable = .{
        .lineHeight = lineHeight,
        .width = width,
        .wrap = wrap,
        .shapeLine = shapeLine,
        .atlas = atlas,
    };

    fn self(p: *anyopaque) *FakeText {
        return @ptrCast(@alignCast(p));
    }

    fn lineHeight(_: *anyopaque, style: TextStyle) f32 {
        return style.size * 1.25;
    }

    fn width(_: *anyopaque, str: []const u8, style: TextStyle) f32 {
        var w: f32 = 0;
        var it = Codepoints{ .str = str };
        while (it.next()) |cp| w += advance(cp.value, style, w);
        return w;
    }

    fn atlas(p: *anyopaque) *const Atlas {
        return &self(p).atlas_store;
    }

    fn wrap(
        _: *anyopaque,
        arena: Allocator,
        str: []const u8,
        style: TextStyle,
        max_w: f32,
    ) Allocator.Error![]text.Line {
        var lines: std.ArrayList(text.Line) = .empty;
        var b = Breaker{ .max_w = max_w };
        var it = Codepoints{ .str = str };
        while (it.peek()) |cp| {
            if (cp.value == '\n') {
                try lines.append(arena, b.line(cp.start));
                it.skip(cp);
                b.restart(it.pos);
                continue;
            }
            const adv = advance(cp.value, style, b.w);
            if (cp.value == ' ') {
                b.breakAfterSpace(cp, adv);
                it.skip(cp);
                continue;
            }
            if (isWide(cp.value) and cp.start > b.start) b.breakBefore(cp.start);
            if (style.wrap and b.w + adv > max_w and cp.start > b.start) {
                try lines.append(arena, b.wrapAt(cp.start));
                continue; // place this character again, on the new line
            }
            b.w += adv;
            it.skip(cp);
            if (isWide(cp.value)) b.breakBefore(it.pos);
        }
        try lines.append(arena, b.line(@intCast(str.len)));
        return lines.toOwnedSlice(arena);
    }

    fn shapeLine(
        p: *anyopaque,
        arena: Allocator,
        str: []const u8,
        style: TextStyle,
        scale: f32,
    ) Atlas.Error![]text.Glyph {
        const f = self(p);
        var glyphs: std.ArrayList(text.Glyph) = .empty;
        const line_px = style.size * 1.25 * scale;
        const gh: u16 = @intFromFloat(@max(1, @round(style.size * scale * 0.75)));
        const top: i32 = @intFromFloat(@round((line_px - @as(f32, @floatFromInt(gh))) / 2));
        var pen: f32 = 0;
        var it = Codepoints{ .str = str };
        while (it.next()) |cp| {
            const adv = advance(cp.value, style, pen);
            defer pen += adv;
            if (cp.value == ' ' or cp.value == '\t') continue;
            const left: i32 = @intFromFloat(@round(pen * scale));
            const right: i32 = @intFromFloat(@round((pen + adv) * scale));
            const gw: u16 = @intCast(@max(1, right - left - 2));
            const slot = try f.boxSlot(gw, gh);
            try glyphs.append(arena, .{ .x = left + 1, .y = top, .slot = slot });
        }
        return glyphs.toOwnedSlice(arena);
    }

    fn boxSlot(f: *FakeText, w: u16, h: u16) Atlas.Error!text.Slot {
        const key = @as(u32, w) << 16 | h;
        if (f.slots.get(key)) |s| return s;
        const slot = f.atlas_store.reserve(w, h) catch |err| {
            // Every remembered slot dies with the atlas; the frame is drawn again.
            f.atlas_store.reset();
            f.slots.clearRetainingCapacity();
            return err;
        };
        for (0..h) |y| @memset(f.atlas_store.row(slot, @intCast(y)), 255);
        f.atlas_store.markDirty(slot);
        try f.slots.put(f.gpa, key, slot);
        return slot;
    }
};

/// Greedy line breaking state: the current line's start and width, and the last place a
/// break is allowed (after a space, or on either side of a CJK character).
const Breaker = struct {
    max_w: f32,
    start: u32 = 0,
    w: f32 = 0,
    /// Where the line would end if broken at the last opportunity, its width there, and
    /// where (and at what width) the next line would start.
    brk: ?struct { end: u32, w: f32, next: u32, next_w: f32 } = null,

    fn restart(b: *Breaker, at: u32) void {
        b.start = at;
        b.w = 0;
        b.brk = null;
    }

    fn line(b: *Breaker, end: u32) text.Line {
        return .{ .start = b.start, .end = end, .width = b.w };
    }

    fn breakAfterSpace(b: *Breaker, cp: Codepoint, adv: f32) void {
        // A run of spaces is one opportunity: the line ends before the run, the next starts after.
        const in_run = if (b.brk) |k| k.next == cp.start and k.next_w == b.w else false;
        if (!in_run) b.brk = .{ .end = cp.start, .w = b.w, .next = cp.start, .next_w = b.w };
        // Spaces hang past the edge; the line ends before them.
        b.w += adv;
        b.brk.?.next = cp.start + cp.len;
        b.brk.?.next_w = b.w;
    }

    fn breakBefore(b: *Breaker, at: u32) void {
        b.brk = .{ .end = at, .w = b.w, .next = at, .next_w = b.w };
    }

    /// Ends the line at the last opportunity, or at `at` when there is none.
    fn wrapAt(b: *Breaker, at: u32) text.Line {
        if (b.brk) |k| if (k.end > b.start) {
            const done: text.Line = .{ .start = b.start, .end = k.end, .width = k.w };
            const rest = b.w - k.next_w;
            b.restart(k.next);
            b.w = rest;
            return done;
        };
        const done = b.line(at);
        b.restart(at);
        return done;
    }
};

const Codepoint = struct { value: u21, start: u32, len: u3 };

/// UTF-8 decoding that never fails: a bad byte reads as U+FFFD, one byte long.
const Codepoints = struct {
    str: []const u8,
    pos: u32 = 0,

    fn peek(it: *const Codepoints) ?Codepoint {
        if (it.pos >= it.str.len) return null;
        const rest = it.str[it.pos..];
        const n = std.unicode.utf8ByteSequenceLength(rest[0]) catch return bad(it.pos);
        if (n > rest.len) return bad(it.pos);
        const v = std.unicode.utf8Decode(rest[0..n]) catch return bad(it.pos);
        return .{ .value = v, .start = it.pos, .len = n };
    }

    fn bad(at: u32) Codepoint {
        return .{ .value = 0xFFFD, .start = at, .len = 1 };
    }

    fn skip(it: *Codepoints, cp: Codepoint) void {
        it.pos = cp.start + cp.len;
    }

    fn next(it: *Codepoints) ?Codepoint {
        const cp = it.peek() orelse return null;
        it.skip(cp);
        return cp;
    }
};

fn advance(cp: u21, style: TextStyle, pen: f32) f32 {
    if (cp == '\t') {
        const stop = style.tab_stop;
        return if (stop > 0) (@floor(pen / stop) + 1) * stop - pen else style.size * 2;
    }
    return if (isWide(cp)) style.size else style.size * 0.5;
}

/// East Asian wide ranges, enough for tests: CJK, kana, Hangul, full-width forms.
fn isWide(cp: u21) bool {
    return (cp >= 0x1100 and cp <= 0x115F) or (cp >= 0x2E80 and cp <= 0xA4CF) or
        (cp >= 0xAC00 and cp <= 0xD7A3) or (cp >= 0xF900 and cp <= 0xFAFF) or
        (cp >= 0xFF00 and cp <= 0xFF60) or (cp >= 0xFFE0 and cp <= 0xFFE6);
}

const testing = std.testing;

fn wrapOf(f: *FakeText, arena: Allocator, str: []const u8, max_w: f32) ![]text.Line {
    return f.system().wrap(arena, str, .{ .size = 10, .wrap = true }, max_w);
}

test "widths: half a size for Latin, a whole size for CJK" {
    var f = try FakeText.init(testing.allocator);
    defer f.deinit();
    try testing.expectEqual(@as(f32, 15), f.system().width("abc", .{ .size = 10 }));
    try testing.expectEqual(@as(f32, 25), f.system().width("a你好", .{ .size = 10 }));
}

test "wrap breaks after spaces and keeps words whole" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var f = try FakeText.init(testing.allocator);
    defer f.deinit();
    const str = "aaa bbb ccc";
    const lines = try wrapOf(&f, arena.allocator(), str, 40);
    try testing.expectEqual(@as(usize, 2), lines.len);
    try testing.expectEqualStrings("aaa bbb", str[lines[0].start..lines[0].end]);
    try testing.expectEqual(@as(f32, 35), lines[0].width);
    try testing.expectEqualStrings("ccc", str[lines[1].start..lines[1].end]);
}

test "wrap breaks between CJK characters, at newlines, and inside overlong words" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var f = try FakeText.init(testing.allocator);
    defer f.deinit();
    const a = arena.allocator();
    const cjk = "你好世界";
    const l1 = try wrapOf(&f, a, cjk, 25);
    try testing.expectEqual(@as(usize, 2), l1.len);
    try testing.expectEqualStrings("你好", cjk[l1[0].start..l1[0].end]);
    const nl = "ab\ncd";
    const l2 = try wrapOf(&f, a, nl, std.math.inf(f32));
    try testing.expectEqual(@as(usize, 2), l2.len);
    try testing.expectEqualStrings("cd", nl[l2[1].start..l2[1].end]);
    const long = "abcdefgh";
    const l3 = try wrapOf(&f, a, long, 20);
    try testing.expectEqual(@as(usize, 2), l3.len);
    try testing.expectEqualStrings("abcd", long[l3[0].start..l3[0].end]);
}

test "shaped glyphs share one bitmap per size" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var f = try FakeText.init(testing.allocator);
    defer f.deinit();
    const g = try f.system().shapeLine(arena.allocator(), "ab c", .{ .size = 10 }, 2);
    try testing.expectEqual(@as(usize, 3), g.len);
    try testing.expectEqual(g[0].slot, g[1].slot);
    try testing.expectEqual(@as(i32, 1), g[0].x);
    try testing.expectEqual(@as(i32, 31), g[2].x);
    try testing.expectEqual(@as(u16, 8), g[0].slot.w);
}
