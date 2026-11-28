//! Numeric instructions (spec §4.3) over raw 64-bit slots: i32 and f32 occupy the low half,
//! so reinterpretations are the identity. Float sign operations act on bits, NaN included.
const std = @import("std");
const Trap = @import("types.zig").Trap;

inline fn lo(x: u64) u32 {
    return @truncate(x);
}

fn toSlot(v: anytype) u64 {
    return switch (@TypeOf(v)) {
        u32 => v,
        u64 => v,
        i32 => @as(u32, @bitCast(v)),
        i64 => @bitCast(v),
        f32 => @as(u32, @bitCast(v)),
        f64 => @bitCast(v),
        bool => @intFromBool(v),
        else => @compileError("not a slot type"),
    };
}

inline fn f32of(x: u64) f32 {
    return @bitCast(lo(x));
}

inline fn f64of(x: u64) f64 {
    return @bitCast(x);
}

/// Runs one numeric instruction on the operand stack `s[0..sp]`; returns the new height.
pub fn run(op: u16, s: []u64, sp: usize) Trap!usize {
    const x = s[sp - 1];
    switch (op) {
        // Comparisons and tests.
        0x45 => s[sp - 1] = toSlot(lo(x) == 0),
        0x50 => s[sp - 1] = toSlot(x == 0),
        0x46...0x4f => return bin(s, sp, toSlot(icmp(u32, op - 0x46, lo(s[sp - 2]), lo(x)))),
        0x51...0x5a => return bin(s, sp, toSlot(icmp(u64, op - 0x51, s[sp - 2], x))),
        0x5b...0x60 => return bin(s, sp, toSlot(fcmp(op - 0x5b, f32of(s[sp - 2]), f32of(x)))),
        0x61...0x66 => return bin(s, sp, toSlot(fcmp(op - 0x61, f64of(s[sp - 2]), f64of(x)))),
        // Integer arithmetic.
        0x67 => s[sp - 1] = @clz(lo(x)),
        0x68 => s[sp - 1] = @ctz(lo(x)),
        0x69 => s[sp - 1] = @popCount(lo(x)),
        0x6a...0x78 => return bin(s, sp, toSlot(try ibin(u32, op - 0x6a, lo(s[sp - 2]), lo(x)))),
        0x79 => s[sp - 1] = @clz(x),
        0x7a => s[sp - 1] = @ctz(x),
        0x7b => s[sp - 1] = @popCount(x),
        0x7c...0x8a => return bin(s, sp, toSlot(try ibin(u64, op - 0x7c, s[sp - 2], x))),
        // Float arithmetic.
        0x8b...0x91 => s[sp - 1] = toSlot(fun(op - 0x8b, f32of(x))),
        0x92...0x98 => return bin(s, sp, toSlot(fbin(op - 0x92, f32of(s[sp - 2]), f32of(x)))),
        0x99...0x9f => s[sp - 1] = toSlot(fun(op - 0x99, f64of(x))),
        0xa0...0xa6 => return bin(s, sp, toSlot(fbin(op - 0xa0, f64of(s[sp - 2]), f64of(x)))),
        // Conversions.
        0xa7 => s[sp - 1] = lo(x),
        0xa8 => s[sp - 1] = toSlot(try trunc(i32, f32of(x))),
        0xa9 => s[sp - 1] = toSlot(try trunc(u32, f32of(x))),
        0xaa => s[sp - 1] = toSlot(try trunc(i32, f64of(x))),
        0xab => s[sp - 1] = toSlot(try trunc(u32, f64of(x))),
        0xac => s[sp - 1] = toSlot(@as(i64, @as(i32, @bitCast(lo(x))))),
        0xad => s[sp - 1] = lo(x),
        0xae => s[sp - 1] = toSlot(try trunc(i64, f32of(x))),
        0xaf => s[sp - 1] = toSlot(try trunc(u64, f32of(x))),
        0xb0 => s[sp - 1] = toSlot(try trunc(i64, f64of(x))),
        0xb1 => s[sp - 1] = toSlot(try trunc(u64, f64of(x))),
        0xb2 => s[sp - 1] = toSlot(@as(f32, @floatFromInt(@as(i32, @bitCast(lo(x)))))),
        0xb3 => s[sp - 1] = toSlot(@as(f32, @floatFromInt(lo(x)))),
        0xb4 => s[sp - 1] = toSlot(@as(f32, @floatFromInt(@as(i64, @bitCast(x))))),
        0xb5 => s[sp - 1] = toSlot(@as(f32, @floatFromInt(x))),
        0xb6 => s[sp - 1] = toSlot(@as(f32, @floatCast(f64of(x)))),
        0xb7 => s[sp - 1] = toSlot(@as(f64, @floatFromInt(@as(i32, @bitCast(lo(x)))))),
        0xb8 => s[sp - 1] = toSlot(@as(f64, @floatFromInt(lo(x)))),
        0xb9 => s[sp - 1] = toSlot(@as(f64, @floatFromInt(@as(i64, @bitCast(x))))),
        0xba => s[sp - 1] = toSlot(@as(f64, @floatFromInt(x))),
        0xbb => s[sp - 1] = toSlot(@as(f64, f32of(x))),
        0xbc...0xbf => {}, // reinterpretations
        0xc0 => s[sp - 1] = toSlot(@as(i32, @as(i8, @bitCast(@as(u8, @truncate(x)))))),
        0xc1 => s[sp - 1] = toSlot(@as(i32, @as(i16, @bitCast(@as(u16, @truncate(x)))))),
        0xc2 => s[sp - 1] = toSlot(@as(i64, @as(i8, @bitCast(@as(u8, @truncate(x)))))),
        0xc3 => s[sp - 1] = toSlot(@as(i64, @as(i16, @bitCast(@as(u16, @truncate(x)))))),
        0xc4 => s[sp - 1] = toSlot(@as(i64, @as(i32, @bitCast(lo(x))))),
        0x100 => s[sp - 1] = toSlot(truncSat(i32, f32of(x))),
        0x101 => s[sp - 1] = toSlot(truncSat(u32, f32of(x))),
        0x102 => s[sp - 1] = toSlot(truncSat(i32, f64of(x))),
        0x103 => s[sp - 1] = toSlot(truncSat(u32, f64of(x))),
        0x104 => s[sp - 1] = toSlot(truncSat(i64, f32of(x))),
        0x105 => s[sp - 1] = toSlot(truncSat(u64, f32of(x))),
        0x106 => s[sp - 1] = toSlot(truncSat(i64, f64of(x))),
        0x107 => s[sp - 1] = toSlot(truncSat(u64, f64of(x))),
        else => unreachable, // the compiler only emits numeric opcodes here
    }
    return sp;
}

inline fn bin(s: []u64, sp: usize, v: u64) usize {
    s[sp - 2] = v;
    return sp - 1;
}

fn Signed(comptime U: type) type {
    return @Int(.signed, @bitSizeOf(U));
}

/// eq, ne, lt_s, lt_u, gt_s, gt_u, le_s, le_u, ge_s, ge_u.
fn icmp(comptime U: type, k: u16, a: U, b: U) bool {
    const S = Signed(U);
    const sa: S = @bitCast(a);
    const sb: S = @bitCast(b);
    return switch (k) {
        0 => a == b,
        1 => a != b,
        2 => sa < sb,
        3 => a < b,
        4 => sa > sb,
        5 => a > b,
        6 => sa <= sb,
        7 => a <= b,
        8 => sa >= sb,
        else => a >= b,
    };
}

/// add, sub, mul, div_s, div_u, rem_s, rem_u, and, or, xor, shl, shr_s, shr_u, rotl, rotr.
fn ibin(comptime U: type, k: u16, a: U, b: U) Trap!U {
    const S = Signed(U);
    const Shift = std.math.Log2Int(U);
    const sh: Shift = @truncate(b);
    const sa: S = @bitCast(a);
    const sb: S = @bitCast(b);
    return switch (k) {
        0 => a +% b,
        1 => a -% b,
        2 => a *% b,
        3 => blk: {
            if (b == 0) return error.IntegerDivideByZero;
            if (sa == std.math.minInt(S) and sb == -1) return error.IntegerOverflow;
            break :blk @bitCast(@divTrunc(sa, sb));
        },
        4 => if (b == 0) error.IntegerDivideByZero else a / b,
        5 => blk: {
            if (b == 0) return error.IntegerDivideByZero;
            if (sb == -1) break :blk 0;
            break :blk @bitCast(@rem(sa, sb));
        },
        6 => if (b == 0) error.IntegerDivideByZero else a % b,
        7 => a & b,
        8 => a | b,
        9 => a ^ b,
        10 => a << sh,
        11 => @bitCast(sa >> sh),
        12 => a >> sh,
        13 => std.math.rotl(U, a, sh),
        else => std.math.rotr(U, a, sh),
    };
}

fn Bits(comptime F: type) type {
    return @Int(.unsigned, @bitSizeOf(F));
}

fn signMask(comptime F: type) Bits(F) {
    return @as(Bits(F), 1) << (@bitSizeOf(F) - 1);
}

/// eq, ne, lt, gt, le, ge; every comparison with NaN except `ne` is false.
fn fcmp(k: u16, a: anytype, b: @TypeOf(a)) bool {
    return switch (k) {
        0 => a == b,
        1 => a != b,
        2 => a < b,
        3 => a > b,
        4 => a <= b,
        else => a >= b,
    };
}

/// abs, neg, ceil, floor, trunc, nearest, sqrt.
fn fun(k: u16, x: anytype) @TypeOf(x) {
    const F = @TypeOf(x);
    const bits: Bits(F) = @bitCast(x);
    return switch (k) {
        0 => @bitCast(bits & ~signMask(F)),
        1 => @bitCast(bits ^ signMask(F)),
        2 => @ceil(x),
        3 => @floor(x),
        4 => @trunc(x),
        5 => nearest(x),
        else => @sqrt(x),
    };
}

/// Rounds to the nearest integer, ties to even, keeping the sign of zero.
fn nearest(x: anytype) @TypeOf(x) {
    const F = @TypeOf(x);
    if (std.math.isNan(x)) return x + x;
    const big: F = comptime @floatFromInt(@as(u64, 1) << std.math.floatMantissaBits(F));
    const mag = @abs(x);
    if (mag >= big) return x;
    return std.math.copysign((mag + big) - big, x);
}

/// add, sub, mul, div, min, max, copysign.
fn fbin(k: u16, a: anytype, b: @TypeOf(a)) @TypeOf(a) {
    const F = @TypeOf(a);
    return switch (k) {
        0 => a + b,
        1 => a - b,
        2 => a * b,
        3 => a / b,
        4, 5 => blk: {
            if (std.math.isNan(a) or std.math.isNan(b)) break :blk a + b;
            if (a == 0 and b == 0) {
                const x: Bits(F) = @bitCast(a);
                const y: Bits(F) = @bitCast(b);
                // min prefers -0, max prefers +0.
                break :blk @bitCast(if (k == 4) x | y else x & y);
            }
            break :blk if ((a < b) == (k == 4)) a else b;
        },
        else => blk: {
            const x: Bits(F) = @bitCast(a);
            const y: Bits(F) = @bitCast(b);
            break :blk @bitCast((x & ~signMask(F)) | (y & signMask(F)));
        },
    };
}

fn pow2(comptime F: type, comptime n: u16) F {
    return @floatFromInt(@as(u128, 1) << n);
}

/// The truncated bounds `lo <= t < hi` that fit integer type `I`.
fn bounds(comptime I: type, comptime F: type) [2]F {
    const n = @typeInfo(I).int.bits;
    if (@typeInfo(I).int.signedness == .signed) return .{ -pow2(F, n - 1), pow2(F, n - 1) };
    return .{ 0, pow2(F, n) };
}

fn trunc(comptime I: type, x: anytype) Trap!I {
    if (std.math.isNan(x)) return error.InvalidConversion;
    const t = @trunc(x);
    const b = comptime bounds(I, @TypeOf(x));
    if (!(t >= b[0] and t < b[1])) return error.IntegerOverflow;
    return @intFromFloat(t);
}

fn truncSat(comptime I: type, x: anytype) I {
    if (std.math.isNan(x)) return 0;
    const t = @trunc(x);
    const b = comptime bounds(I, @TypeOf(x));
    if (t < b[0]) return std.math.minInt(I);
    if (t >= b[1]) return std.math.maxInt(I);
    return @intFromFloat(t);
}

test "division traps and float edge cases follow the specification" {
    const t = std.testing;
    var s = [_]u64{ 0x8000_0000, 0xffff_ffff };
    try t.expectError(error.IntegerOverflow, run(0x6d, &s, 2));
    s = .{ 0x8000_0000, 0xffff_ffff };
    try t.expectEqual(@as(usize, 1), try run(0x6f, &s, 2));
    try t.expectEqual(@as(u64, 0), s[0]);
    try t.expectEqual(@as(f32, 2), nearest(@as(f32, 2.5)));
    try t.expectEqual(@as(f32, -4), nearest(@as(f32, -3.5)));
    try t.expect(std.math.signbit(nearest(@as(f64, -0.25))));
    try t.expectError(error.IntegerOverflow, trunc(i32, @as(f32, 2147483648.0)));
    try t.expectEqual(@as(u32, 0), try trunc(u32, @as(f64, -0.9)));
    try t.expectEqual(std.math.maxInt(i64), truncSat(i64, std.math.inf(f64)));
}
