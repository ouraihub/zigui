//! f64 转文本，输出与参照引擎逐字节一致。
//! - `display`：最短往返表示；NaN 写 `NaN`，无穷写 `inf` / `-inf`。
//! - `debug`：同 `display`，但 |x| 不在 [1e-4, 1e16) 时用 `1e20` 式指数，整数值带 `.0`。
//! - `fixed` / `sci`：按 f64 的精确二进制值舍入，正好在中点时取偶数（0.125 → 0.12）。
//! 都不分配内存，用 `{f}` 写出。

const std = @import("std");
const Writer = std.Io.Writer;

pub const Fixed = struct {
    value: f64,
    prec: u8,
    /// 非负数前加 `+`。
    plus: bool = false,

    pub fn format(self: Fixed, w: *Writer) Writer.Error!void {
        return writeFixed(w, self.value, self.prec, self.plus);
    }
};

pub const Sci = struct {
    value: f64,
    prec: u8,

    pub fn format(self: Sci, w: *Writer) Writer.Error!void {
        return writeSci(w, self.value, self.prec);
    }
};

pub const Display = struct {
    value: f64,

    pub fn format(self: Display, w: *Writer) Writer.Error!void {
        if (try writeNonFinite(w, self.value)) return;
        return w.print("{d}", .{self.value});
    }
};

pub const Debug = struct {
    value: f64,

    pub fn format(self: Debug, w: *Writer) Writer.Error!void {
        const v = self.value;
        if (try writeNonFinite(w, v)) return;
        const a = @abs(v);
        if (a != 0 and (a < 1e-4 or a >= 1e16)) return w.print("{e}", .{v});
        var buf: [64]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, "{d}", .{v}) catch unreachable; // |v| < 1e16：至多 40 字节
        try w.writeAll(s);
        if (std.mem.findScalar(u8, s, '.') == null) try w.writeAll(".0");
    }
};

pub fn fixed(value: f64, prec: u8) Fixed {
    return .{ .value = value, .prec = prec };
}

pub fn signedFixed(value: f64, prec: u8) Fixed {
    return .{ .value = value, .prec = prec, .plus = true };
}

pub fn sci(value: f64, prec: u8) Sci {
    return .{ .value = value, .prec = prec };
}

pub fn display(value: f64) Display {
    return .{ .value = value };
}

pub fn debug(value: f64) Debug {
    return .{ .value = value };
}

fn writeNonFinite(w: *Writer, v: f64) Writer.Error!bool {
    if (std.math.isNan(v)) {
        try w.writeAll("NaN");
        return true;
    }
    if (std.math.isInf(v)) {
        try w.writeAll(if (v < 0) "-inf" else "inf");
        return true;
    }
    return false;
}

/// 十进制精确展开：|v| = digits × 10^-frac。`digits` 无前导零；v = 0 时长度为 0。
const Exact = struct {
    buf: [810]u8 = undefined,
    len: usize = 0,
    frac: usize = 0,

    fn digits(self: *const Exact) []const u8 {
        return self.buf[self.buf.len - self.len ..];
    }
};

fn exactDigits(v: f64) Exact {
    var out: Exact = .{};
    const bits: u64 = @bitCast(v);
    const raw_exp: i32 = @intCast((bits >> 52) & 0x7ff);
    var mant: u64 = bits & ((1 << 52) - 1);
    var exp: i32 = undefined;
    if (raw_exp == 0) {
        exp = -1074;
    } else {
        mant |= 1 << 52;
        exp = raw_exp - 1075;
    }
    if (mant == 0) return out;
    const tz = @ctz(mant);
    mant >>= @intCast(tz);
    exp += @intCast(tz);

    // 大整数，32 位一节，低位在前。最大约 2550 位。
    var limbs: [90]u32 = @splat(0);
    var n: usize = 0;
    limbs[0] = @truncate(mant);
    limbs[1] = @truncate(mant >> 32);
    n = if (limbs[1] != 0) 2 else 1;
    if (exp >= 0) {
        var k: u32 = @intCast(exp);
        while (k > 0) {
            const s: u5 = @intCast(@min(k, 31));
            mulSmall(&limbs, &n, @as(u32, 1) << s);
            k -= s;
        }
    } else {
        out.frac = @intCast(-exp);
        var k = out.frac;
        while (k > 0) {
            const s = @min(k, 13); // 5^13 < 2^32
            mulSmall(&limbs, &n, std.math.pow(u32, 5, @intCast(s)));
            k -= s;
        }
    }

    var end = out.buf.len;
    while (n > 0) {
        var rem: u64 = 0;
        var i = n;
        while (i > 0) {
            i -= 1;
            const cur = (rem << 32) | limbs[i];
            limbs[i] = @intCast(cur / 1_000_000_000);
            rem = cur % 1_000_000_000;
        }
        while (n > 0 and limbs[n - 1] == 0) n -= 1;
        for (0..9) |_| {
            end -= 1;
            out.buf[end] = '0' + @as(u8, @intCast(rem % 10));
            rem /= 10;
        }
    }
    while (end < out.buf.len and out.buf[end] == '0') end += 1;
    out.len = out.buf.len - end;
    return out;
}

fn mulSmall(limbs: []u32, n: *usize, m: u32) void {
    var carry: u64 = 0;
    for (limbs[0..n.*]) |*l| {
        const p = @as(u64, l.*) * m + carry;
        l.* = @truncate(p);
        carry = p >> 32;
    }
    if (carry != 0) {
        limbs[n.*] = @intCast(carry);
        n.* += 1;
    }
}

/// `d[keep..]` 决定是否进位：大于一半、或正好一半且保留部分末位为奇数。
fn roundsUp(d: []const u8, keep: usize, last_kept_odd: bool) bool {
    if (keep >= d.len) return false;
    if (d[keep] != '5') return d[keep] > '5';
    for (d[keep + 1 ..]) |c| if (c != '0') return true;
    return last_kept_odd;
}

/// 末位加一；返回是否溢出到新的最高位（全为 9）。
fn increment(d: []u8) bool {
    var i = d.len;
    while (i > 0) {
        i -= 1;
        if (d[i] == '9') {
            d[i] = '0';
        } else {
            d[i] += 1;
            return false;
        }
    }
    return true;
}

fn writeSign(w: *Writer, v: f64, plus: bool) Writer.Error!void {
    if (std.math.signbit(v)) try w.writeByte('-') else if (plus) try w.writeByte('+');
}

fn writeFixed(w: *Writer, v: f64, prec: u8, plus: bool) Writer.Error!void {
    if (try writeNonFinite(w, v)) return;
    try writeSign(w, v, plus);
    const ex = exactDigits(v);
    const d = ex.digits();
    // 左补零到整数部分至少一位：pad 个 '0' 接在 d 前面。
    const pad = if (d.len > ex.frac) 0 else ex.frac + 1 - d.len;
    const total = pad + d.len;
    const int_len = total - ex.frac;
    const keep = @min(total, int_len + prec);
    var kept: [309 + std.math.maxInt(u8)]u8 = undefined;
    for (0..keep) |i| kept[i] = if (i < pad) '0' else d[i - pad];
    const tail_odd = keep > 0 and (kept[keep - 1] - '0') % 2 == 1;
    const rest = if (keep < pad) d else d[keep - pad ..];
    const up = if (keep < pad) false else roundsUp(rest, 0, tail_odd);
    var start: usize = 1;
    var int_digits = int_len;
    if (up and increment(kept[0..keep])) {
        start = 0;
        int_digits += 1;
    }
    var buf: [kept.len + 1]u8 = undefined;
    buf[0] = '1';
    @memcpy(buf[1..][0..keep], kept[0..keep]);
    const all = buf[start .. keep + 1];
    try w.writeAll(all[0..int_digits]);
    if (prec == 0) return;
    try w.writeByte('.');
    try w.writeAll(all[int_digits..]);
    try w.splatByteAll('0', prec - (all.len - int_digits));
}

fn writeSci(w: *Writer, v: f64, prec: u8) Writer.Error!void {
    if (try writeNonFinite(w, v)) return;
    try writeSign(w, v, false);
    const ex = exactDigits(v);
    const d = ex.digits();
    if (d.len == 0) {
        try w.writeByte('0');
        if (prec > 0) {
            try w.writeByte('.');
            try w.splatByteAll('0', prec);
        }
        return w.writeAll("e0");
    }
    var e: i64 = @as(i64, @intCast(d.len)) - @as(i64, @intCast(ex.frac)) - 1;
    const want = @as(usize, prec) + 1;
    var kept: [1 + @as(usize, std.math.maxInt(u8))]u8 = undefined;
    for (0..want) |i| kept[i] = if (i < d.len) d[i] else '0';
    if (roundsUp(d, want, (kept[want - 1] - '0') % 2 == 1) and increment(kept[0..want])) {
        kept[0] = '1';
        e += 1;
    }
    try w.writeByte(kept[0]);
    if (prec > 0) {
        try w.writeByte('.');
        try w.writeAll(kept[1..want]);
    }
    try w.print("e{d}", .{e});
}

fn expectFmt(expected: []const u8, value: anytype) !void {
    var buf: [1200]u8 = undefined;
    const s = try std.fmt.bufPrint(&buf, "{f}", .{value});
    try std.testing.expectEqualStrings(expected, s);
}

test "fixed rounds exact ties to even and keeps the sign of zero" {
    try expectFmt("0.12", fixed(0.125, 2));
    try expectFmt("0.38", fixed(0.375, 2));
    try expectFmt("-2.06", fixed(-2.0625, 2));
    try expectFmt("2.19", fixed(2.1875, 2));
    try expectFmt("2.67", fixed(2.675, 2)); // 2.675 的二进制值略小于 2.675
    try expectFmt("-0.00", fixed(-0.0001, 2));
    try expectFmt("-0.000", fixed(-0.0, 3));
    try expectFmt("9.10", fixed(9.0999999, 2));
    try expectFmt("10.00", fixed(9.999, 2));
    try expectFmt("0.000", fixed(5e-324, 3));
    try expectFmt("100000000000000000000.00", fixed(1e20, 2));
    try expectFmt("2", fixed(2.5, 0));
    try expectFmt("+1.000", signedFixed(1, 3));
    try expectFmt("+0.000", signedFixed(0, 3));
    try expectFmt("-1.000", signedFixed(-1, 3));
    try expectFmt("NaN", fixed(std.math.nan(f64), 2));
    try expectFmt("-inf", fixed(-std.math.inf(f64), 2));
}

test "sci uses exact digits, no exponent sign or padding" {
    try expectFmt("1.250e-1", sci(0.125, 3));
    try expectFmt("2.000e-9", sci(2e-9, 3));
    try expectFmt("1.000e20", sci(1e20, 3));
    try expectFmt("1.000e0", sci(0.9999999, 3));
    try expectFmt("0.000e0", sci(0, 3));
    try expectFmt("-4.941e-324", sci(-5e-324, 3)); // 最小次正规数精确值 4.9406…e-324
}

test "display and debug match the reference number text" {
    var a: f64 = 0.1;
    std.mem.doNotOptimizeAway(&a);
    try expectFmt("0.30000000000000004", display(a + 0.2));
    try expectFmt("-1", display(-1));
    try expectFmt("NaN", display(std.math.nan(f64)));
    try expectFmt("3.0", debug(3));
    try expectFmt("2.5", debug(2.5));
    try expectFmt("1e20", debug(1e20));
    try expectFmt("1e-5", debug(0.00001));
    try expectFmt("0.0001", debug(0.0001));
    try expectFmt("1000000000000000.0", debug(1e15));
    try expectFmt("1e16", debug(1e16));
}
