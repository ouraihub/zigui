//! Each piece owns a disjoint range of the frame's display list. Its origin
//! is on the math axis (the center of a minus), not the top of the line.
const std = @import("std");
const ui = @import("zigui_ui");
const sym = @import("markdown_math_symbols.zig");
const eq = sym.eq;
const oneOf = sym.oneOf;
const Style = ui.text_system.TextStyle;
pub const Error = error{ Unsupported, OutOfMemory };

const Mark = struct {
    x: f32 = 0,
    y: f32 = 0,
    content: union(enum) {
        text: struct { bytes: []const u8, style: Style },
        rule: struct { dx: f32, dy: f32, width: f32 },
    },
};

pub const Box = struct {
    width: f32,
    height: f32,
    marks: []const Mark,

    pub fn paint(self: Box, canvas: *ui.Canvas, x: f32, y: f32, ink: ui.Color) void {
        for (self.marks) |m| {
            const at = ui.Point{ .x = x + m.x, .y = y + m.y };
            switch (m.content) {
                .text => |t| canvas.text(at, t.bytes, t.style, ink),
                .rule => |r| canvas.line(at, .{ .x = at.x + r.dx, .y = at.y + r.dy }, .{ .color = ink, .width = r.width }),
            }
        }
    }
};

pub const Face = struct {
    style: Style,
    display: bool,
    alphabet: sym.Alphabet = .normal,

    pub fn script(self: Face) Face {
        var f = self;
        f.display = false;
        f.style.size = @min(self.style.size, @max(7, self.style.size * 0.72));
        return f;
    }
};

pub const Piece = struct {
    start: usize,
    end: usize,
    w: f32 = 0,
    up: f32 = 0,
    down: f32 = 0,
    kind: sym.Kind = .ordinary,

    pub fn height(self: Piece) f32 {
        return self.up + self.down;
    }
};

pub const Builder = struct {
    c: *ui.Context,
    marks: std.ArrayList(Mark) = .empty,

    pub fn empty(b: *Builder) Piece {
        const i = b.marks.items.len;
        return .{ .start = i, .end = i };
    }

    fn add(b: *Builder, m: Mark) Error!void {
        if (b.marks.items.len >= 3072) return error.Unsupported;
        try b.marks.append(b.c.alloc(), m);
    }

    pub fn move(b: *Builder, p: Piece, x: f32, y: f32) void {
        for (b.marks.items[p.start..p.end]) |*m| {
            m.x += x;
            m.y += y;
        }
    }

    pub fn place(b: *Builder, out: *Piece, p: Piece, x: f32, y: f32) void {
        b.move(p, x, y);
        out.end = @max(out.end, p.end);
        out.w = @max(out.w, x + p.w);
        out.up = @max(out.up, p.up - y);
        out.down = @max(out.down, p.down + y);
    }

    pub fn finish(b: *Builder, p: Piece) ?Box {
        if (p.start == p.end or !(p.w > 0 and p.w <= 32768 and p.height() <= 16384)) return null;
        b.move(p, 0, p.up);
        return .{ .width = p.w, .height = p.height(), .marks = b.marks.items };
    }

    pub fn text(b: *Builder, bytes: []const u8, style: Style, k: sym.Kind) Error!Piece {
        var p = b.empty();
        const h = b.c.text.lineHeight(style);
        p.w = b.c.text.width(bytes, style);
        p.up = h / 2;
        p.down = h / 2;
        p.kind = k;
        try b.add(.{ .y = -p.up, .content = .{ .text = .{ .bytes = bytes, .style = style } } });
        p.end += 1;
        return p;
    }

    pub fn glyph(b: *Builder, s: []const u8, f: Face) Error!Piece {
        var style = f.style;
        if (s.len == 1) {
            if (f.alphabet.code(s[0])) |cp| {
                const buf = try b.c.alloc().alloc(u8, 4);
                const n = std.unicode.utf8Encode(cp, buf) catch unreachable;
                return b.text(buf[0..n], style, .ordinary);
            }
        }
        const k = sym.kind(s);
        const cp = std.unicode.utf8Decode(s) catch return error.Unsupported;
        if (f.alphabet == .normal and (std.ascii.isAlphabetic(s[0]) or
            (cp >= 'α' and cp <= 'ϵ'))) style.italic = true;
        if (k == .large or k == .integral) {
            style.size *= if (f.display) @as(f32, 1.55) else 1.15;
        }
        return b.text(s, style, k);
    }

    fn line(b: *Builder, x: f32, y: f32, x2: f32, y2: f32, em: f32) Error!void {
        try b.add(.{ .x = x, .y = y, .content = .{ .rule = .{
            .dx = x2 - x,
            .dy = y2 - y,
            .width = @max(0.8, em * 0.055),
        } } });
    }

    pub fn scripts(b: *Builder, base: Piece, top: ?Piece, bottom: ?Piece, em: f32, stack: bool) Piece {
        var out = base;
        if (stack) {
            const w = @max(base.w, if (top) |p| p.w else 0, if (bottom) |p| p.w else 0);
            b.move(base, (w - base.w) / 2, 0);
            out.w = w;
            if (top) |p| b.place(&out, p, (w - p.w) / 2, -base.up - p.down);
            if (bottom) |p| b.place(&out, p, (w - p.w) / 2, base.down + p.up);
        } else {
            const x = base.w + em * 0.04;
            const rise = @max(em * 0.42, base.up - em * 0.20);
            const drop = @max(em * 0.30, base.down - em * 0.28);
            if (top) |p| b.place(&out, p, x, -@max(rise, p.down));
            if (bottom) |p| b.place(&out, p, x, @max(drop, p.up - if (top == null) em * 0.1 else 0));
        }
        return out;
    }

    pub fn fraction(b: *Builder, num: Piece, den: Piece, em: f32, binom: bool) Error!Piece {
        var out = Piece{ .start = num.start, .end = den.end };
        const w = @max(num.w, den.w) + 0.28 * em;
        const gap = if (binom) @as(f32, 0) else 0.09 * em;
        b.place(&out, num, (w - num.w) / 2, -gap - num.down);
        b.place(&out, den, (w - den.w) / 2, gap + den.up);
        out.w = w;
        if (binom) return b.fence(out, "(", ")", em);
        try b.line(0, 0, w, 0, em);
        out.end = b.marks.items.len;
        return out;
    }

    pub fn root(b: *Builder, body: Piece, index: ?Piece, em: f32) Error!Piece {
        var out = body;
        const x = if (index) |p| @max(0, p.w - 0.33 * em) else 0;
        if (index) |p| {
            out.start = p.start;
            b.place(&out, p, 0, -0.08 * em - p.down);
        }
        b.place(&out, body, x + 0.84 * em, 0);
        const y = -body.up - 0.04 * em;
        const low = body.down - 0.09 * em;
        try b.line(x, 0.04 * em, x + 0.20 * em, -0.04 * em, em);
        try b.line(x + 0.20 * em, -0.04 * em, x + 0.40 * em, low, em);
        try b.line(x + 0.40 * em, low, x + 0.72 * em, y, em);
        try b.line(x + 0.72 * em, y, out.w, y, em);
        out.up = @max(out.up, -y + 0.08 * em);
        out.end = b.marks.items.len;
        return out;
    }

    pub fn accent(b: *Builder, body: Piece, name: []const u8, em: f32) Error!Piece {
        var out = body;
        const under = eq(name, "underline");
        const y = if (under) body.down else -body.up;
        const w = body.w;
        const h = 0.16 * em;
        if (oneOf(name, "hat widehat")) {
            try b.line(0, y, w / 2, y - h, em);
            try b.line(w / 2, y - h, w, y, em);
        } else if (oneOf(name, "dot ddot")) {
            const d = if (eq(name, "dot")) @as(f32, 0) else h * 0.55;
            try b.line(w / 2 - d, y, w / 2 - d, y - h / 2, em * 1.5);
            if (d > 0) try b.line(w / 2 + d, y, w / 2 + d, y - h / 2, em * 1.5);
        } else {
            try b.line(0, y, w, y, em);
            if (oneOf(name, "vec overrightarrow")) {
                const dx = @min(w, h);
                try b.line(w - dx, y - h / 2, w, y, em);
                try b.line(w - dx, y + h / 2, w, y, em);
            }
        }
        if (under) out.down += h else out.up += h * 1.3;
        out.end = b.marks.items.len;
        return out;
    }

    pub fn fence(b: *Builder, body: Piece, left: []const u8, right: []const u8, em: f32) Error!Piece {
        var out = body;
        const top = -@max(body.up, 0.55 * em);
        const bottom = @max(body.down, 0.55 * em);
        const w = try b.side(left, 0, top, bottom, em);
        b.move(body, w, 0);
        out.w += w;
        out.w += try b.side(right, out.w, top, bottom, em);
        out.up = -top + 0.04 * em;
        out.down = bottom + 0.04 * em;
        out.end = b.marks.items.len;
        return out;
    }

    // Keep stroke weight and width independent of matrix height. Coordinates
    // below are normalized from the outside toward the inside of the fence.
    fn side(b: *Builder, s: []const u8, x: f32, top: f32, bottom: f32, em: f32) Error!f32 {
        if (eq(s, ".")) return 0;
        if (!oneOf(s, "( ) [ ] { } | ‖ ⟨ ⟩ ⌈ ⌉ ⌊ ⌋")) return error.Unsupported;
        const pad = 0.11 * em;
        if (oneOf(s, "| ‖")) {
            try b.line(x + pad, top, x + pad, bottom, em);
            if (eq(s, "|")) return 2 * pad;
            try b.line(x + 2.5 * pad, top, x + 2.5 * pad, bottom, em);
            return 3.5 * pad;
        }
        const w = 0.31 * em;
        const reverse = oneOf(s, ") ] } ⟩ ⌉ ⌋");
        const a = x + pad + if (reverse) w else 0;
        const d = if (reverse) -w else w;
        const h = bottom - top;
        const mid = top + h / 2;
        if (oneOf(s, "[ ] ⌈ ⌉ ⌊ ⌋")) {
            try b.line(a, top, a, bottom, em);
            if (!oneOf(s, "⌊ ⌋")) try b.line(a, top, a + d, top, em);
            if (!oneOf(s, "⌈ ⌉")) try b.line(a, bottom, a + d, bottom, em);
        } else if (oneOf(s, "⟨ ⟩")) {
            try b.line(a + d, top, a, mid, em);
            try b.line(a, mid, a + d, bottom, em);
        } else if (oneOf(s, "{ }")) {
            const r = @min(h / 6, w * 0.75);
            for ([_]f32{ -1, 1 }) |sign| {
                const y = mid + sign * h / 2;
                try b.line(a + d, y, a + d / 2, y - sign * r, em);
                try b.line(a + d / 2, y - sign * r, a + d / 2, mid + sign * r, em);
                try b.line(a + d / 2, mid + sign * r, a, mid, em);
            }
        } else {
            var px = a + d;
            var py = top;
            for (1..13) |i| {
                const t = @as(f32, @floatFromInt(i)) / 6 - 1;
                const nx = a + d * t * t;
                const ny = mid + t * h / 2;
                try b.line(px, py, nx, ny, em);
                px = nx;
                py = ny;
            }
        }
        return w + 2 * pad;
    }
};
