//! A bounded reader for the WebAssembly binary format (spec §5.1–5.2). Every read checks the
//! remaining length; integers reject over-long or non-canonical LEB128 encodings.
const std = @import("std");

pub const Error = error{Malformed};

pub const Reader = struct {
    bytes: []const u8,
    pos: usize = 0,

    pub fn done(r: *const Reader) bool {
        return r.pos == r.bytes.len;
    }

    pub fn remaining(r: *const Reader) usize {
        return r.bytes.len - r.pos;
    }

    pub fn byte(r: *Reader) Error!u8 {
        if (r.pos >= r.bytes.len) return error.Malformed;
        defer r.pos += 1;
        return r.bytes[r.pos];
    }

    pub fn take(r: *Reader, n: usize) Error![]const u8 {
        if (n > r.remaining()) return error.Malformed;
        defer r.pos += n;
        return r.bytes[r.pos..][0..n];
    }

    /// A little-endian fixed-width integer, as used by `f32.const` and `f64.const`.
    pub fn fixed(r: *Reader, comptime T: type) Error!T {
        const n = @sizeOf(T);
        const b = try r.take(n);
        return std.mem.readInt(T, b[0..n], .little);
    }

    /// Unsigned LEB128 of at most ceil(bits / 7) bytes whose unused high bits are zero.
    pub fn uleb(r: *Reader, comptime T: type) Error!T {
        const bits = @typeInfo(T).int.bits;
        var acc: u64 = 0;
        var shift: u32 = 0;
        while (true) {
            const b = try r.byte();
            const low: u64 = b & 0x7f;
            acc |= low << @intCast(shift);
            if (shift + 7 >= bits) {
                const keep = bits - shift;
                if (b & 0x80 != 0 or (keep < 7 and low >> @intCast(keep) != 0))
                    return error.Malformed;
                return @intCast(acc);
            }
            if (b & 0x80 == 0) return @intCast(acc);
            shift += 7;
        }
    }

    /// Signed LEB128; the final byte's unused bits must repeat the sign bit.
    pub fn sleb(r: *Reader, comptime T: type) Error!T {
        const bits = @typeInfo(T).int.bits;
        var acc: u64 = 0;
        var shift: u32 = 0;
        while (true) {
            const b = try r.byte();
            const low: u64 = b & 0x7f;
            acc |= low << @intCast(shift);
            if (shift + 7 >= bits) {
                if (b & 0x80 != 0) return error.Malformed;
                const keep = bits - shift;
                const rest = low >> @intCast(keep - 1);
                const ones = (@as(u64, 1) << @intCast(8 - keep)) - 1;
                if (rest != 0 and rest != ones) return error.Malformed;
                if (rest != 0 and shift + 7 < 64) acc |= ~@as(u64, 0) << @intCast(shift + 7);
                break;
            }
            shift += 7;
            if (b & 0x80 == 0) {
                if (low & 0x40 != 0) acc |= ~@as(u64, 0) << @intCast(shift);
                break;
            }
        }
        const wide: i64 = @bitCast(acc);
        return @intCast(wide);
    }

    /// A length-prefixed UTF-8 name.
    pub fn name(r: *Reader) Error![]const u8 {
        const len = try r.uleb(u32);
        const s = try r.take(len);
        if (!std.unicode.utf8ValidateSlice(s)) return error.Malformed;
        return s;
    }

    /// A vector length, bounded by the bytes left so a hostile count cannot force a huge
    /// allocation: every element takes at least one byte.
    pub fn count(r: *Reader) Error!u32 {
        const n = try r.uleb(u32);
        if (n > r.remaining()) return error.Malformed;
        return n;
    }
};

test "LEB128 accepts canonical values and rejects over-long encodings" {
    const t = std.testing;
    var r: Reader = .{ .bytes = &.{ 0xe5, 0x8e, 0x26 } };
    try t.expectEqual(@as(u32, 624485), try r.uleb(u32));
    r = .{ .bytes = &.{ 0xc0, 0xbb, 0x78 } };
    try t.expectEqual(@as(i32, -123456), try r.sleb(i32));
    r = .{ .bytes = &.{ 0xff, 0xff, 0xff, 0xff, 0x0f } };
    try t.expectEqual(@as(u32, 0xffff_ffff), try r.uleb(u32));
    r = .{ .bytes = &.{ 0xff, 0xff, 0xff, 0xff, 0x1f } };
    try t.expectError(error.Malformed, r.uleb(u32));
    r = .{ .bytes = &.{ 0x80, 0x80, 0x80, 0x80, 0x80, 0x00 } };
    try t.expectError(error.Malformed, r.uleb(u32));
    r = .{ .bytes = &.{ 0xff, 0xff, 0xff, 0xff, 0x7f } };
    try t.expectEqual(@as(i32, -1), try r.sleb(i32));
    r = .{ .bytes = &.{ 0xff, 0xff, 0xff, 0xff, 0x4f } };
    try t.expectError(error.Malformed, r.sleb(i32));
    r = .{ .bytes = &.{ 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x7f } };
    try t.expectEqual(std.math.minInt(i64), try r.sleb(i64));
}
