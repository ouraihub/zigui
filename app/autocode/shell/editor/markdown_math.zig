//! Native, frame-local TeX subset. Parsing composes measured pieces; only
//! Box.paint touches a canvas. As for Canvas.text, source bytes live one frame.
const std = @import("std");
const ui = @import("zigui_ui");
const boxes = @import("markdown_math_boxes.zig");
const sym = @import("markdown_math_symbols.zig");
const eq = sym.eq;
const oneOf = sym.oneOf;
const Face = boxes.Face;
const Piece = boxes.Piece;
const Error = boxes.Error;
pub const Box = boxes.Box;

pub fn layout(c: *ui.Context, tex: []const u8, style: ui.text_system.TextStyle, display: bool) ?Box {
    if (tex.len == 0 or tex.len > 8192 or !(style.size > 0 and style.size <= 256) or
        !std.unicode.utf8ValidateSlice(tex)) return null;
    for (tex) |ch| if (ch < 32 and !std.ascii.isWhitespace(ch)) return null;
    var parser = Parser{ .rest = tex, .b = .{ .c = c } };
    var f = Face{ .style = style, .display = display };
    f.style.wrap = false;
    f.style.truncate = false;
    f.style.italic = false;
    const p = parser.row(f, .formula) catch return null;
    if (parser.rest.len != 0) return null;
    return parser.b.finish(p);
}

const Stop = enum { formula, group, index, fence, cell };

const Parser = struct {
    rest: []const u8,
    b: boxes.Builder,
    depth: usize = 0,
    atoms: usize = 0,

    fn skip(p: *Parser) void {
        p.rest = std.mem.trimStart(u8, p.rest, " \t\n\r");
    }

    fn take(p: *Parser, prefix: []const u8) bool {
        if (!std.mem.startsWith(u8, p.rest, prefix)) return false;
        p.rest = p.rest[prefix.len..];
        return true;
    }

    fn control(p: *Parser, word: []const u8) bool {
        return std.mem.startsWith(u8, p.rest, word) and
            (p.rest.len == word.len or !std.ascii.isAlphabetic(p.rest[word.len]));
    }

    fn scalar(p: *Parser) Error![]const u8 {
        if (p.rest.len == 0) return error.Unsupported;
        const n = std.unicode.utf8ByteSequenceLength(p.rest[0]) catch return error.Unsupported;
        const result = p.rest[0..n];
        p.rest = p.rest[n..];
        return result;
    }

    fn command(p: *Parser) Error![]const u8 {
        var n: usize = 0;
        while (n < p.rest.len and std.ascii.isAlphabetic(p.rest[n])) n += 1;
        if (n == 0) return p.scalar();
        const name = p.rest[0..n];
        p.rest = p.rest[n..];
        return name;
    }

    fn row(p: *Parser, face: Face, stop: Stop) Error!Piece {
        var f = face;
        var out = p.b.empty();
        var previous: ?sym.Kind = null;
        var gap: f32 = 0;
        while (true) {
            p.skip();
            if (p.rest.len == 0 or p.rest[0] == '}') break;
            if (stop == .index and p.rest[0] == ']') break;
            if (stop == .fence and p.control("\\right")) break;
            if (stop == .cell and (p.rest[0] == '&' or p.control("\\end") or
                std.mem.startsWith(u8, p.rest, "\\\\"))) break;
            if (p.take("~")) {
                gap += f.style.size / 3;
                continue;
            }
            if (p.rest[0] == '\\') {
                const saved = p.rest;
                p.rest = p.rest[1..];
                const name = try p.command();
                if (sym.space(name)) |space| {
                    gap += space * f.style.size;
                    continue;
                }
                if (oneOf(name, "displaystyle textstyle scriptstyle scriptscriptstyle")) {
                    f = face;
                    f.display = eq(name, "displaystyle");
                    if (oneOf(name, "scriptstyle scriptscriptstyle")) f = f.script();
                    if (eq(name, "scriptscriptstyle")) f = f.script();
                    continue;
                }
                p.rest = saved;
            }
            var item = try p.atom(f);
            if (item.kind == .binary and (previous == null or switch (previous.?) {
                .binary, .relation, .open, .punct, .large, .integral => true,
                else => false,
            })) item.kind = .ordinary;
            item = try p.scripted(item, f);
            if (previous) |prev| gap += spacing(prev, item.kind) * f.style.size;
            p.b.place(&out, item, @max(0, out.w + gap), 0);
            previous = item.kind;
            gap = 0;
        }
        out.w += @max(0, gap);
        return out;
    }

    fn spacing(l: sym.Kind, r: sym.Kind) f32 {
        if (l == .open or r == .close or r == .punct) return 0;
        if (l == .relation or r == .relation) return 0.275;
        if (l == .binary or r == .binary) return 0.21;
        if (l == .punct or l == .large or l == .integral or l == .limit or
            (l == .function and r != .open) or r == .function or r == .limit or
            r == .large or r == .integral) return 0.15;
        return 0;
    }

    fn scripted(p: *Parser, base: Piece, f: Face) Error!Piece {
        var stack = f.display and (base.kind == .large or base.kind == .limit);
        p.skip();
        if (base.kind == .large or base.kind == .limit or base.kind == .integral) {
            if (p.control("\\limits")) {
                _ = p.take("\\limits");
                stack = true;
            } else if (p.control("\\nolimits")) {
                _ = p.take("\\nolimits");
                stack = false;
            }
        }
        var top: ?Piece = null;
        var bottom: ?Piece = null;
        while (true) {
            p.skip();
            if (p.take("^")) {
                if (top != null) return error.Unsupported;
                top = try p.argument(f.script());
            } else if (p.take("_")) {
                if (bottom != null) return error.Unsupported;
                bottom = try p.argument(f.script());
            } else if (p.take("'")) {
                if (top != null) return error.Unsupported;
                const prime: []const u8 = if (!p.take("'")) "′" else if (p.take("'")) "‴" else "″";
                top = try p.b.glyph(prime, f.script());
            } else break;
        }
        if (top == null and bottom == null) return base;
        return p.b.scripts(base, top, bottom, f.style.size, stack);
    }

    fn argument(p: *Parser, f: Face) Error!Piece {
        p.skip();
        const piece = try p.atom(f);
        if (piece.start == piece.end) return error.Unsupported;
        return piece;
    }

    fn atom(p: *Parser, f: Face) Error!Piece {
        if (p.depth >= 24 or p.atoms >= 1536 or p.rest.len == 0) return error.Unsupported;
        p.depth += 1;
        p.atoms += 1;
        defer p.depth -= 1;
        if (p.take("{")) {
            const group = try p.row(f, .group);
            if (!p.take("}")) return error.Unsupported;
            return group;
        }
        if (!p.take("\\")) {
            switch (p.rest[0]) {
                '}', '^', '_', '&', '$', '#', '%', '\'', '~' => return error.Unsupported,
                else => {},
            }
            const ch = try p.scalar();
            return p.b.glyph(if (eq(ch, "-")) "−" else ch, f);
        }
        const name = try p.command();
        if (sym.symbol(name)) |s| return p.b.glyph(s, f);
        if (eq(name, "bmod")) return p.b.text("mod", f.style, .binary);
        if (oneOf(name, "argmax argmin limsup liminf")) {
            const label: []const u8 = if (eq(name, "argmax")) "arg max" else if (eq(name, "argmin"))
                "arg min"
            else if (eq(name, "limsup")) "lim sup" else "lim inf";
            return p.b.text(label, f.style, .limit);
        }
        if (sym.function(name)) |kind| return p.b.text(name, f.style, kind);
        const em = f.style.size;
        if (oneOf(name, "frac dfrac tfrac binom dbinom tbinom")) {
            const large = name[0] == 'd' or (name[0] != 't' and f.display);
            var child = if (large) f else f.script();
            child.display = false;
            const num = try p.argument(child);
            const den = try p.argument(child);
            return p.b.fraction(num, den, em, std.mem.endsWith(u8, name, "binom"));
        }
        if (eq(name, "sqrt")) {
            p.skip();
            var index: ?Piece = null;
            if (p.take("[")) {
                index = try p.row(f.script().script(), .index);
                if (!p.take("]") or index.?.height() == 0) return error.Unsupported;
            }
            const body = try p.argument(f);
            return p.b.root(body, index, em);
        }
        if (eq(name, "left")) {
            const left = try p.delimiter();
            const body = try p.row(f, .fence);
            if (!p.take("\\right") or body.height() == 0) return error.Unsupported;
            const right = try p.delimiter();
            return p.b.fence(body, left, right, em);
        }
        if (oneOf(name, "overline underline bar hat widehat vec overrightarrow dot ddot")) {
            const body = try p.argument(f);
            return p.b.accent(body, name, em);
        }
        if (eq(name, "begin")) return p.matrix(f);
        if (oneOf(name, "text mbox textrm textsf textbf textit texttt operatorname")) {
            var style = f.style;
            const op = eq(name, "operatorname");
            const limits = op and p.take("*");
            style.italic = eq(name, "textit");
            if (eq(name, "textbf")) style.weight = .bold;
            if (eq(name, "texttt")) style.mono = true;
            if (eq(name, "textsf")) style.font.family = "Segoe UI";
            if (eq(name, "textrm")) style.font.family = "Cambria";
            const text = try p.literal();
            return p.b.text(text, style, if (limits) .limit else if (op) .function else .ordinary);
        }
        if (oneOf(name, "mathrm mathit mathbf boldsymbol bm mathcal mathscr mathbb mathfrak mathsf mathtt")) {
            var next = f;
            next.style.italic = eq(name, "mathit");
            next.alphabet = .roman;
            if (eq(name, "mathit")) next.alphabet = .italic;
            if (eq(name, "mathbb")) next.alphabet = .blackboard;
            if (oneOf(name, "mathcal mathscr")) next.alphabet = .script;
            if (eq(name, "mathfrak")) next.alphabet = .fraktur;
            if (oneOf(name, "mathbf boldsymbol bm")) next.style.weight = .bold;
            if (oneOf(name, "boldsymbol bm")) next.alphabet = f.alphabet;
            if (eq(name, "mathtt")) next.style.mono = true;
            if (eq(name, "mathsf")) next.style.font.family = "Segoe UI";
            if (eq(name, "mathrm")) next.style.font.family = "Cambria";
            return p.argument(next);
        }
        return error.Unsupported;
    }

    fn delimiter(p: *Parser) Error![]const u8 {
        p.skip();
        if (p.take("\\")) return sym.symbol(try p.command()) orelse error.Unsupported;
        if (p.rest.len == 0 or p.rest[0] == '{' or p.rest[0] == '}') return error.Unsupported;
        return p.scalar();
    }

    fn literal(p: *Parser) Error![]const u8 {
        p.skip();
        if (!p.take("{")) return error.Unsupported;
        var escaped = false;
        var end: usize = 0;
        while (end < p.rest.len) : (end += 1) {
            switch (p.rest[end]) {
                '}' => break,
                '{', '$', '\r', '\n', '%' => return error.Unsupported,
                '\\' => {
                    escaped = true;
                    end += 1;
                    if (end >= p.rest.len or
                        std.mem.indexOfScalar(u8, "{}$%#&_ ", p.rest[end]) == null)
                        return error.Unsupported;
                },
                else => {},
            }
        }
        if (end == 0 or end == p.rest.len) return error.Unsupported;
        const text = p.rest[0..end];
        p.rest = p.rest[end + 1 ..];
        if (!escaped) return text;
        const buf = try p.b.c.alloc().alloc(u8, end);
        var used: usize = 0;
        for (text) |ch| {
            if (ch == '\\') continue;
            buf[used] = ch;
            used += 1;
        }
        return buf[0..used];
    }

    fn matrix(p: *Parser, face: Face) Error!Piece {
        const env = try p.literal();
        const aligned = oneOf(env, "aligned align align* split");
        const cases = eq(env, "cases");
        if (!aligned and !cases and !oneOf(env, "matrix pmatrix bmatrix Bmatrix vmatrix Vmatrix smallmatrix gathered gather gather* array"))
            return error.Unsupported;
        const spec = if (eq(env, "array")) try p.literal() else "";
        for (spec) |ch| if (ch != 'l' and ch != 'c' and ch != 'r') return error.Unsupported;
        var f = if (eq(env, "smallmatrix")) face.script() else face;
        f.display = aligned or oneOf(env, "gathered gather gather*");
        const Cell = struct { item: Piece, row: usize, col: usize };
        var cells: std.ArrayList(Cell) = .empty;
        var widths: [24]f32 = @splat(0);
        var above: [48]f32 = @splat(0);
        var below: [48]f32 = @splat(0);
        var i: usize = 0;
        var j: usize = 0;
        var cols: usize = 0;
        var out = p.b.empty();
        while (true) {
            if (i >= above.len or j >= widths.len or cells.items.len >= 256 or
                (spec.len != 0 and j >= spec.len)) return error.Unsupported;
            const cell = try p.row(f, .cell);
            try cells.append(p.b.c.alloc(), .{ .item = cell, .row = i, .col = j });
            widths[j] = @max(widths[j], cell.w);
            above[i] = @max(above[i], cell.up);
            below[i] = @max(below[i], cell.down);
            cols = @max(cols, j + 1);
            if (p.take("&")) {
                j += 1;
                continue;
            }
            i += 1;
            j = 0;
            if (!p.take("\\\\")) break;
            p.skip();
            if (p.control("\\end")) break;
        }
        if (!p.take("\\end") or !eq(try p.literal(), env) or out.start == p.b.marks.items.len)
            return error.Unsupported;
        const em = f.style.size;
        var origins: [widths.len]f32 = undefined;
        var w: f32 = 0;
        for (0..cols) |col| {
            if (col != 0) w += if (!aligned) em else if (col % 2 == 1) em * 0.26 else em * 2;
            origins[col] = w;
            w += widths[col];
        }
        var axes: [above.len]f32 = undefined;
        var h: f32 = 0;
        for (0..i) |r| {
            if (r != 0) h += em * 0.2;
            axes[r] = h + above[r];
            h += above[r] + below[r];
        }
        for (cells.items) |cell| {
            const col = cell.col;
            const free = widths[col] - cell.item.w;
            const align_char: u8 = if (spec.len != 0) spec[col] else if (cases) 'l' else if (!aligned)
                'c'
            else if (col % 2 == 0) 'r' else 'l';
            const dx = switch (align_char) {
                'r' => free,
                'l' => 0,
                else => free / 2,
            };
            p.b.move(cell.item, origins[col] + dx, axes[cell.row] - h / 2);
        }
        out.w = w;
        out.up = h / 2;
        out.down = h / 2;
        out.end = p.b.marks.items.len;
        if (cases) return p.b.fence(out, "{", ".", em);
        if (eq(env, "pmatrix")) return p.b.fence(out, "(", ")", em);
        if (eq(env, "bmatrix")) return p.b.fence(out, "[", "]", em);
        if (eq(env, "Bmatrix")) return p.b.fence(out, "{", "}", em);
        if (eq(env, "vmatrix")) return p.b.fence(out, "|", "|", em);
        if (eq(env, "Vmatrix")) return p.b.fence(out, "‖", "‖", em);
        return out;
    }
};

test {
    _ = @import("markdown_math_test.zig");
}
