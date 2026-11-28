//! Attribute values: numbers, lengths, colors and transforms.
const std = @import("std");

pub const Error = error{ InvalidSvg, UnsupportedSvg };

/// Straight (not premultiplied) color, components in 0..1.
pub const Color = struct {
    r: f32,
    g: f32,
    b: f32,
    a: f32 = 1,

    pub const black: Color = .{ .r = 0, .g = 0, .b = 0 };
};

/// `url` names a paint server (a gradient id) in the same document.
pub const Paint = union(enum) { none, color: Color, current, url: []const u8 };

/// Row-major affine matrix [a c e; b d f].
pub const Matrix = struct {
    a: f32 = 1,
    b: f32 = 0,
    c: f32 = 0,
    d: f32 = 1,
    e: f32 = 0,
    f: f32 = 0,

    pub const identity: Matrix = .{};

    /// `m` applied after `self`: points go through `self` first.
    pub fn then(self: Matrix, m: Matrix) Matrix {
        return .{
            .a = m.a * self.a + m.c * self.b,
            .b = m.b * self.a + m.d * self.b,
            .c = m.a * self.c + m.c * self.d,
            .d = m.b * self.c + m.d * self.d,
            .e = m.a * self.e + m.c * self.f + m.e,
            .f = m.b * self.e + m.d * self.f + m.f,
        };
    }

    pub fn apply(m: Matrix, x: f32, y: f32) [2]f32 {
        return .{ m.a * x + m.c * y + m.e, m.b * x + m.d * y + m.f };
    }

    /// Geometric-mean scale, used for stroke widths under non-uniform scaling.
    pub fn scale(m: Matrix) f32 {
        return @sqrt(@abs(m.a * m.d - m.b * m.c));
    }
};

/// Reads numbers in path data and lists: separators are commas and whitespace, signs and a
/// second decimal point start a new number.
pub const Scanner = struct {
    src: []const u8,
    i: usize = 0,

    pub fn done(s: *Scanner) bool {
        s.skip();
        return s.i >= s.src.len;
    }

    pub fn skip(s: *Scanner) void {
        while (s.i < s.src.len and (std.ascii.isWhitespace(s.src[s.i]) or s.src[s.i] == ',')) s.i += 1;
    }

    pub fn peek(s: *Scanner) ?u8 {
        s.skip();
        return if (s.i < s.src.len) s.src[s.i] else null;
    }

    pub fn number(s: *Scanner) Error!f32 {
        s.skip();
        const start = s.i;
        if (s.i < s.src.len and (s.src[s.i] == '+' or s.src[s.i] == '-')) s.i += 1;
        var digits = false;
        while (s.i < s.src.len and std.ascii.isDigit(s.src[s.i])) : (s.i += 1) digits = true;
        if (s.i < s.src.len and s.src[s.i] == '.') {
            s.i += 1;
            while (s.i < s.src.len and std.ascii.isDigit(s.src[s.i])) : (s.i += 1) digits = true;
        }
        if (!digits) return error.InvalidSvg;
        if (s.i < s.src.len and (s.src[s.i] == 'e' or s.src[s.i] == 'E')) {
            const mark = s.i;
            s.i += 1;
            if (s.i < s.src.len and (s.src[s.i] == '+' or s.src[s.i] == '-')) s.i += 1;
            if (s.i < s.src.len and std.ascii.isDigit(s.src[s.i])) {
                while (s.i < s.src.len and std.ascii.isDigit(s.src[s.i])) s.i += 1;
            } else s.i = mark;
        }
        const value = std.fmt.parseFloat(f32, s.src[start..s.i]) catch return error.InvalidSvg;
        if (!std.math.isFinite(value)) return error.InvalidSvg;
        return value;
    }

    /// An arc flag, which may be written without a separator before the next number.
    pub fn flag(s: *Scanner) Error!bool {
        s.skip();
        if (s.i >= s.src.len) return error.InvalidSvg;
        const ch = s.src[s.i];
        if (ch != '0' and ch != '1') return error.InvalidSvg;
        s.i += 1;
        return ch == '1';
    }
};

/// A length in user units. Only unitless and `px` lengths are accepted.
pub fn length(text: []const u8) Error!f32 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    const body = if (std.mem.endsWith(u8, trimmed, "px")) trimmed[0 .. trimmed.len - 2] else trimmed;
    if (std.mem.endsWith(u8, body, "%")) return error.UnsupportedSvg;
    var s: Scanner = .{ .src = body };
    const value = try s.number();
    if (!s.done()) return error.UnsupportedSvg;
    return value;
}

/// A number or percentage in 0..1, e.g. `opacity`.
pub fn unit(text: []const u8) Error!f32 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (std.mem.endsWith(u8, trimmed, "%")) {
        return std.math.clamp((try length(trimmed[0 .. trimmed.len - 1])) / 100, 0, 1);
    }
    return std.math.clamp(try length(trimmed), 0, 1);
}

pub fn paint(text: []const u8) Error!Paint {
    const t = std.mem.trim(u8, text, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(t, "none")) return .none;
    if (std.ascii.eqlIgnoreCase(t, "currentColor")) return .current;
    if (std.mem.startsWith(u8, t, "url(")) {
        // `url(#id)`, optionally followed by a fallback that this renderer does not need.
        const close = std.mem.indexOfScalar(u8, t, ')') orelse return error.InvalidSvg;
        const inner = std.mem.trim(u8, t[4..close], " \t'\"");
        if (inner.len < 2 or inner[0] != '#') return error.UnsupportedSvg; // external reference
        return .{ .url = inner[1..] };
    }
    return .{ .color = try color(t) };
}

pub fn color(text: []const u8) Error!Color {
    const t = std.mem.trim(u8, text, " \t\r\n");
    if (t.len > 0 and t[0] == '#') {
        const hex = t[1..];
        const digit = struct {
            fn at(h: []const u8, i: usize) Error!f32 {
                const v = std.fmt.charToDigit(h[i], 16) catch return error.InvalidSvg;
                return @floatFromInt(v);
            }
        }.at;
        return switch (hex.len) {
            3, 4 => .{
                .r = try digit(hex, 0) / 15,
                .g = try digit(hex, 1) / 15,
                .b = try digit(hex, 2) / 15,
                .a = if (hex.len == 4) try digit(hex, 3) / 15 else 1,
            },
            6, 8 => .{
                .r = (try digit(hex, 0) * 16 + try digit(hex, 1)) / 255,
                .g = (try digit(hex, 2) * 16 + try digit(hex, 3)) / 255,
                .b = (try digit(hex, 4) * 16 + try digit(hex, 5)) / 255,
                .a = if (hex.len == 8) (try digit(hex, 6) * 16 + try digit(hex, 7)) / 255 else 1,
            },
            else => error.InvalidSvg,
        };
    }
    if (std.mem.startsWith(u8, t, "rgb(") or std.mem.startsWith(u8, t, "rgba(")) {
        const open = std.mem.indexOfScalar(u8, t, '(').?;
        if (t[t.len - 1] != ')') return error.InvalidSvg;
        var s: Scanner = .{ .src = t[open + 1 .. t.len - 1] };
        var parts: [4]f32 = .{ 0, 0, 0, 1 };
        var n: usize = 0;
        while (!s.done()) : (n += 1) {
            if (n == 4) return error.InvalidSvg;
            parts[n] = try s.number();
            if (s.i < s.src.len and s.src[s.i] == '%') {
                s.i += 1;
                parts[n] = parts[n] / 100 * (if (n < 3) @as(f32, 255) else 1);
            }
        }
        if (n < 3) return error.InvalidSvg;
        return .{
            .r = std.math.clamp(parts[0] / 255, 0, 1),
            .g = std.math.clamp(parts[1] / 255, 0, 1),
            .b = std.math.clamp(parts[2] / 255, 0, 1),
            .a = std.math.clamp(parts[3], 0, 1),
        };
    }
    for (named) |entry| {
        if (std.ascii.eqlIgnoreCase(t, entry[0])) return hexWord(entry[1]);
    }
    if (std.ascii.eqlIgnoreCase(t, "transparent")) return .{ .r = 0, .g = 0, .b = 0, .a = 0 };
    return error.UnsupportedSvg;
}

fn hexWord(v: u24) Color {
    return .{
        .r = @as(f32, @floatFromInt(v >> 16)) / 255,
        .g = @as(f32, @floatFromInt((v >> 8) & 0xff)) / 255,
        .b = @as(f32, @floatFromInt(v & 0xff)) / 255,
    };
}

/// The CSS basic color keywords.
const named = [_]struct { []const u8, u24 }{
    .{ "black", 0x000000 },   .{ "white", 0xffffff },  .{ "silver", 0xc0c0c0 },
    .{ "gray", 0x808080 },    .{ "grey", 0x808080 },   .{ "red", 0xff0000 },
    .{ "maroon", 0x800000 },  .{ "yellow", 0xffff00 }, .{ "olive", 0x808000 },
    .{ "lime", 0x00ff00 },    .{ "green", 0x008000 },  .{ "aqua", 0x00ffff },
    .{ "teal", 0x008080 },    .{ "blue", 0x0000ff },   .{ "navy", 0x000080 },
    .{ "fuchsia", 0xff00ff }, .{ "purple", 0x800080 }, .{ "orange", 0xffa500 },
};

pub fn transform(text: []const u8) Error!Matrix {
    var result: Matrix = .identity;
    var rest = std.mem.trim(u8, text, " \t\r\n,");
    while (rest.len > 0) {
        const open = std.mem.indexOfScalar(u8, rest, '(') orelse return error.InvalidSvg;
        const close = std.mem.indexOfScalarPos(u8, rest, open, ')') orelse return error.InvalidSvg;
        const name = std.mem.trim(u8, rest[0..open], " \t\r\n,");
        var s: Scanner = .{ .src = rest[open + 1 .. close] };
        var args: [6]f32 = @splat(0);
        var n: usize = 0;
        while (!s.done()) : (n += 1) {
            if (n == 6) return error.InvalidSvg;
            args[n] = try s.number();
        }
        const m: Matrix = if (std.mem.eql(u8, name, "matrix") and n == 6)
            .{ .a = args[0], .b = args[1], .c = args[2], .d = args[3], .e = args[4], .f = args[5] }
        else if (std.mem.eql(u8, name, "translate") and (n == 1 or n == 2))
            .{ .e = args[0], .f = if (n == 2) args[1] else 0 }
        else if (std.mem.eql(u8, name, "scale") and (n == 1 or n == 2))
            .{ .a = args[0], .d = if (n == 2) args[1] else args[0] }
        else if (std.mem.eql(u8, name, "rotate") and (n == 1 or n == 3)) blk: {
            const r = args[0] * std.math.pi / 180;
            const rot: Matrix = .{ .a = @cos(r), .b = @sin(r), .c = -@sin(r), .d = @cos(r) };
            if (n == 1) break :blk rot;
            const to: Matrix = .{ .e = -args[1], .f = -args[2] };
            break :blk to.then(rot).then(.{ .e = args[1], .f = args[2] });
        } else if (std.mem.eql(u8, name, "skewX") and n == 1)
            .{ .c = @tan(args[0] * std.math.pi / 180) }
        else if (std.mem.eql(u8, name, "skewY") and n == 1)
            .{ .b = @tan(args[0] * std.math.pi / 180) }
        else
            return error.InvalidSvg;
        // The list applies right to left: the last transform acts on points first.
        result = m.then(result);
        rest = std.mem.trim(u8, rest[close + 1 ..], " \t\r\n,");
    }
    return result;
}
