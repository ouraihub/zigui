//! Results of DirectWrite layout kept by string, style and one parameter (a width for line
//! breaks, a scale for glyphs). Values are owned by the cache; it starts over when full.
const std = @import("std");
const Allocator = std.mem.Allocator;
const text = @import("../../../text/system.zig");
const Coverage = @import("dwrite_api.zig").Coverage;

pub const Kind = enum(u8) { width = 'w', lines = 'l', glyphs = 'g' };
pub const Value = union(Kind) { width: f32, lines: []text.Line, glyphs: []text.Glyph };

pub const Cache = struct {
    gpa: Allocator,
    max: u32,
    map: std.StringHashMapUnmanaged(Value) = .empty,
    hits: u64 = 0,
    misses: u64 = 0,

    pub fn deinit(c: *Cache) void {
        c.clear();
        c.map.deinit(c.gpa);
        c.* = undefined;
    }

    /// The lookup key in `scratch`: kind, style, the parameter and the string.
    pub fn key(
        scratch: Allocator,
        kind: Kind,
        style: text.TextStyle,
        param: u32,
        str: []const u8,
        coverage: Coverage,
    ) Allocator.Error![]u8 {
        const family = style.font.family orelse "";
        const fallbacks = style.font.fallbacks;
        const features = style.font.features;
        const custom = family.len != 0 or fallbacks.len != 0 or features.len != 0;
        const len_size = @sizeOf(usize);
        var extra: usize = if (custom) 3 * len_size + family.len + features.len * 8 else 0;
        for (fallbacks) |name| extra += len_size + name.len;
        const k = try scratch.alloc(u8, 16 + extra + str.len);
        k[0] = @backingInt(kind);
        k[1] = @as(u8, @intFromBool(style.mono)) | @as(u8, @intFromBool(style.wrap)) << 1 |
            @as(u8, @intFromBool(custom)) << 2 | @as(u8, @backingInt(coverage)) << 3 |
            @as(u8, @intFromBool(style.italic)) << 5;
        std.mem.writeInt(u16, k[2..4], @backingInt(style.weight), .little);
        std.mem.writeInt(u32, k[4..8], @bitCast(style.size), .little);
        std.mem.writeInt(u32, k[8..12], param, .little);
        std.mem.writeInt(u32, k[12..16], @bitCast(style.tab_stop), .little);
        var offset: usize = 16;
        if (custom) {
            // Length prefixes keep the primary, ordered list, features and text unambiguous.
            appendName(k, &offset, family);
            std.mem.writeInt(usize, k[offset..][0..len_size], fallbacks.len, .little);
            offset += len_size;
            for (fallbacks) |name| appendName(k, &offset, name);
            std.mem.writeInt(usize, k[offset..][0..len_size], features.len, .little);
            offset += len_size;
            for (features) |feature| {
                @memcpy(k[offset..][0..4], &feature.tag);
                offset += 4;
                std.mem.writeInt(u32, k[offset..][0..4], feature.value, .little);
                offset += 4;
            }
        }
        @memcpy(k[offset..], str);
        return k;
    }

    fn appendName(k: []u8, offset: *usize, name: []const u8) void {
        const len_size = @sizeOf(usize);
        std.mem.writeInt(usize, k[offset.*..][0..len_size], name.len, .little);
        offset.* += len_size;
        @memcpy(k[offset.*..][0..name.len], name);
        offset.* += name.len;
    }

    pub fn find(c: *Cache, k: []const u8) ?Value {
        const v = c.map.get(k) orelse {
            c.misses += 1;
            return null;
        };
        c.hits += 1;
        return v;
    }

    /// Keeps `value` (from `gpa`) under a copy of `k`; frees `value` if that fails.
    pub fn store(c: *Cache, k: []const u8, value: Value) Allocator.Error!void {
        errdefer free(c.gpa, value);
        if (c.map.count() >= c.max) c.clear();
        const owned = try c.gpa.dupe(u8, k);
        errdefer c.gpa.free(owned);
        try c.map.put(c.gpa, owned, value);
    }

    pub fn clear(c: *Cache) void {
        var it = c.map.iterator();
        while (it.next()) |e| {
            c.gpa.free(e.key_ptr.*);
            free(c.gpa, e.value_ptr.*);
        }
        c.map.clearRetainingCapacity();
    }

    fn free(gpa: Allocator, v: Value) void {
        switch (v) {
            .width => {},
            .lines => |l| gpa.free(l),
            .glyphs => |g| gpa.free(g),
        }
    }
};

test "a full cache starts over, and owns what it keeps" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var c: Cache = .{ .gpa = std.testing.allocator, .max = 2 };
    defer c.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "a", "b", "c" }) |s| {
        const k = try Cache.key(a, .lines, .{}, 0, s, .grayscale);
        try c.store(k, .{ .lines = try std.testing.allocator.dupe(text.Line, &.{.{
            .start = 0,
            .end = 1,
            .width = 1,
        }}) });
    }
    try std.testing.expectEqual(@as(u32, 1), c.map.count());
    try std.testing.expect(c.find(try Cache.key(a, .lines, .{}, 0, "c", .grayscale)) != null);
    try std.testing.expect(c.find(try Cache.key(a, .lines, .{}, 0, "a", .grayscale)) == null);
}
