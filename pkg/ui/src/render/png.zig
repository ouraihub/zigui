//! Pixels in memory and PNG files of them. `Pixmap` holds premultiplied BGRA8 in sRGB-encoded
//! values, as Direct3D's B8G8R8A8_UNORM does. PNG encoding uses stored (uncompressed) zlib
//! blocks: these files are test snapshots, not assets. Decoding reads 8-bit RGB/RGBA,
//! non-interlaced, which is what this encoder and common tools write.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Pixmap = struct {
    w: u32,
    h: u32,
    /// Row-major, `0xAARRGGBB` per pixel (BGRA bytes in memory), premultiplied.
    data: []u32,

    pub fn init(gpa: Allocator, w: u32, h: u32) Allocator.Error!Pixmap {
        const data = try gpa.alloc(u32, @as(usize, w) * h);
        @memset(data, 0);
        return .{ .w = w, .h = h, .data = data };
    }

    pub fn deinit(p: *Pixmap, gpa: Allocator) void {
        gpa.free(p.data);
        p.* = undefined;
    }

    pub fn fill(p: *Pixmap, argb: u32) void {
        @memset(p.data, argb);
    }

    pub fn at(p: Pixmap, x: u32, y: u32) u32 {
        return p.data[@as(usize, y) * p.w + x];
    }
};

pub const DecodeError = error{ NotPng, Unsupported, Corrupt, TooLarge } || Allocator.Error;

const signature = "\x89PNG\r\n\x1a\n";
/// Largest stored deflate block.
const max_stored = 65535;

/// The PNG file of `p`, un-premultiplied to straight RGBA. Caller owns the bytes.
pub fn encode(gpa: Allocator, p: Pixmap) Allocator.Error![]u8 {
    // Filter-0 scanlines of straight RGBA.
    const stride = 1 + @as(usize, p.w) * 4;
    const raw = try gpa.alloc(u8, stride * p.h);
    defer gpa.free(raw);
    for (0..p.h) |y| {
        const line = raw[y * stride ..][0..stride];
        line[0] = 0;
        for (0..p.w) |x| {
            const rgba = unpremul(p.data[y * p.w + x]);
            @memcpy(line[1 + x * 4 ..][0..4], &rgba);
        }
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, signature);

    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], p.w, .big);
    std.mem.writeInt(u32, ihdr[4..8], p.h, .big);
    ihdr[8..13].* = .{ 8, 6, 0, 0, 0 }; // 8-bit RGBA, deflate, adaptive filter, no interlace
    try chunk(gpa, &out, "IHDR", &ihdr);

    var z: std.ArrayList(u8) = .empty;
    defer z.deinit(gpa);
    try z.appendSlice(gpa, &.{ 0x78, 0x01 });
    var rest: []const u8 = raw;
    while (true) {
        const n = @min(rest.len, max_stored);
        const final: u8 = if (n == rest.len) 1 else 0;
        try z.append(gpa, final);
        var lens: [4]u8 = undefined;
        std.mem.writeInt(u16, lens[0..2], @intCast(n), .little);
        std.mem.writeInt(u16, lens[2..4], ~@as(u16, @intCast(n)), .little);
        try z.appendSlice(gpa, &lens);
        try z.appendSlice(gpa, rest[0..n]);
        rest = rest[n..];
        if (final == 1) break;
    }
    var adler: [4]u8 = undefined;
    std.mem.writeInt(u32, &adler, std.hash.Adler32.hash(raw), .big);
    try z.appendSlice(gpa, &adler);
    try chunk(gpa, &out, "IDAT", z.items);
    try chunk(gpa, &out, "IEND", "");
    return out.toOwnedSlice(gpa);
}

fn chunk(gpa: Allocator, out: *std.ArrayList(u8), kind: *const [4]u8, data: []const u8) !void {
    var len: [4]u8 = undefined;
    std.mem.writeInt(u32, &len, @intCast(data.len), .big);
    try out.appendSlice(gpa, &len);
    try out.appendSlice(gpa, kind);
    try out.appendSlice(gpa, data);
    var crc = std.hash.Crc32.init();
    crc.update(kind);
    crc.update(data);
    var sum: [4]u8 = undefined;
    std.mem.writeInt(u32, &sum, crc.final(), .big);
    try out.appendSlice(gpa, &sum);
}

/// A premultiplied `0xAARRGGBB` pixel as straight RGBA bytes.
pub fn unpremul(px: u32) [4]u8 {
    const a: u32 = px >> 24;
    if (a == 0) return .{ 0, 0, 0, 0 };
    const ch = struct {
        fn f(v: u32, alpha: u32) u8 {
            return @intCast(@min(255, (v * 255 + alpha / 2) / alpha));
        }
    }.f;
    return .{ ch((px >> 16) & 0xff, a), ch((px >> 8) & 0xff, a), ch(px & 0xff, a), @intCast(a) };
}

/// Straight RGBA bytes as a premultiplied `0xAARRGGBB` pixel.
pub fn premul(rgba: [4]u8) u32 {
    const a: u32 = rgba[3];
    const m = struct {
        fn f(v: u8, alpha: u32) u32 {
            return (@as(u32, v) * alpha + 127) / 255;
        }
    }.f;
    return a << 24 | m(rgba[0], a) << 16 | m(rgba[1], a) << 8 | m(rgba[2], a);
}

/// Maximum decoded pixels and scanline bytes accepted from untrusted files.
pub const max_decode_pixels: u64 = 16 * 1024 * 1024;
pub const max_decode_bytes: u64 = 64 * 1024 * 1024;

/// The pixels of a PNG file. Caller owns the result.
pub fn decode(gpa: Allocator, bytes: []const u8) DecodeError!Pixmap {
    if (bytes.len < signature.len or !std.mem.eql(u8, bytes[0..8], signature)) return error.NotPng;
    var pos: usize = 8;
    var w: u32 = 0;
    var h: u32 = 0;
    var channels: usize = 0;
    var idat: std.ArrayList(u8) = .empty;
    defer idat.deinit(gpa);
    while (pos + 12 <= bytes.len) {
        const len = std.mem.readInt(u32, bytes[pos..][0..4], .big);
        if (len > bytes.len - pos - 12) return error.Corrupt;
        const kind = bytes[pos + 4 ..][0..4];
        const data = bytes[pos + 8 ..][0..len];
        pos += 12 + len;
        if (std.mem.eql(u8, kind, "IHDR")) {
            if (len != 13) return error.Corrupt;
            w = std.mem.readInt(u32, data[0..4], .big);
            h = std.mem.readInt(u32, data[4..8], .big);
            if (data[8] != 8 or data[10] != 0 or data[11] != 0 or data[12] != 0)
                return error.Unsupported;
            channels = switch (data[9]) {
                2 => 3,
                6 => 4,
                else => return error.Unsupported,
            };
        } else if (std.mem.eql(u8, kind, "IDAT")) {
            try idat.appendSlice(gpa, data);
        } else if (std.mem.eql(u8, kind, "IEND")) break;
    }
    if (channels == 0 or w == 0 or h == 0) return error.Corrupt;
    if (w > @import("image.zig").max_side or h > @import("image.zig").max_side or @as(u64, w) * h > max_decode_pixels) return error.TooLarge;
    const stride64 = @as(u64, w) * channels;
    const expected64 = (stride64 + 1) * h;
    if (expected64 > max_decode_bytes) return error.TooLarge;
    const stride: usize = @intCast(stride64);
    const expected: usize = @intCast(expected64);

    var in: std.Io.Reader = .fixed(idat.items);
    const raw = try gpa.alloc(u8, expected);
    defer gpa.free(raw);
    var writer = std.Io.Writer.fixed(raw);
    var dec: std.compress.flate.Decompress = .init(&in, .zlib, &.{});
    _ = dec.reader.streamRemaining(&writer) catch return error.Corrupt;
    if (writer.end != expected) return error.Corrupt;

    var pm = try Pixmap.init(gpa, w, h);
    errdefer pm.deinit(gpa);
    const prev = try gpa.alloc(u8, stride);
    defer gpa.free(prev);
    @memset(prev, 0);
    for (0..h) |y| {
        const line = raw[y * (stride + 1) ..][0 .. stride + 1];
        const cur = line[1..];
        try unfilter(line[0], cur, prev, channels);
        for (0..w) |x| {
            const px = cur[x * channels ..];
            const a: u8 = if (channels == 4) px[3] else 255;
            pm.data[y * w + x] = premul(.{ px[0], px[1], px[2], a });
        }
        @memcpy(prev, cur);
    }
    return pm;
}

fn unfilter(filter: u8, cur: []u8, prev: []const u8, bpp: usize) DecodeError!void {
    for (cur, 0..) |*b, i| {
        const left: u8 = if (i >= bpp) cur[i - bpp] else 0;
        const up = prev[i];
        const ul: u8 = if (i >= bpp) prev[i - bpp] else 0;
        b.* +%= switch (filter) {
            0 => 0,
            1 => left,
            2 => up,
            3 => @intCast((@as(u16, left) + up) / 2),
            4 => paeth(left, up, ul),
            else => return error.Corrupt,
        };
    }
}

fn paeth(a: u8, b: u8, c: u8) u8 {
    const p: i16 = @as(i16, a) + b - c;
    const pa = @abs(p - a);
    const pb = @abs(p - b);
    const pc = @abs(p - c);
    if (pa <= pb and pa <= pc) return a;
    return if (pb <= pc) b else c;
}

const testing = std.testing;

test "encode then decode returns the same pixels" {
    var p = try Pixmap.init(testing.allocator, 300, 230); // > one stored block
    defer p.deinit(testing.allocator);
    for (p.data, 0..) |*px, i| {
        const a: u32 = @intCast(i % 256);
        px.* = premul(.{ @intCast(i % 251), @intCast(i % 7 * 30), 200, @intCast(a) });
    }
    const bytes = try encode(testing.allocator, p);
    defer testing.allocator.free(bytes);
    var q = try decode(testing.allocator, bytes);
    defer q.deinit(testing.allocator);
    try testing.expectEqual(p.w, q.w);
    for (p.data, q.data) |a, b| {
        // Un-premultiplying then premultiplying again is exact for 8-bit values.
        try testing.expectEqual(a, b);
    }
}

test "decode rejects files that are not PNG or are truncated" {
    try testing.expectError(error.NotPng, decode(testing.allocator, "GIF89a"));
    try testing.expectError(error.Corrupt, decode(testing.allocator, signature ++ "\x00\x00"));
}

test "decode rejects excessive pixel dimensions before inflation" {
    var bytes: [33]u8 = undefined;
    @memcpy(bytes[0..8], signature);
    std.mem.writeInt(u32, bytes[8..12], 13, .big);
    @memcpy(bytes[12..16], "IHDR");
    std.mem.writeInt(u32, bytes[16..20], 0x0100_0000, .big);
    std.mem.writeInt(u32, bytes[20..24], 0x0100_0000, .big);
    bytes[24..29].* = .{ 8, 6, 0, 0, 0 };
    @memset(bytes[29..33], 0);
    try testing.expectError(error.TooLarge, decode(testing.allocator, &bytes));
}
