//! A bounded XML tokenizer for icon files: start/end/empty tags with attributes.
//! Skips the prolog, comments, processing instructions, doctype and character data.
//! Entities other than the five predefined ones and numeric references are rejected.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = Allocator.Error || error{InvalidSvg};

pub const Attribute = struct { name: []const u8, value: []const u8 };

pub const Token = union(enum) {
    /// `empty` is true for `<tag/>`, which has no matching end token.
    open: struct { name: []const u8, attributes: []const Attribute, empty: bool },
    close: []const u8,
};

pub const max_attributes = 64;

pub const Tokenizer = struct {
    src: []const u8,
    i: usize = 0,

    /// Null at the end of input. Strings borrow `src` unless an entity required a copy in
    /// `arena`.
    pub fn next(t: *Tokenizer, arena: Allocator) Error!?Token {
        while (true) {
            const lt = std.mem.indexOfScalarPos(u8, t.src, t.i, '<') orelse {
                t.i = t.src.len;
                return null;
            };
            t.i = lt + 1;
            if (t.startsWith("!--")) {
                t.i = (std.mem.indexOfPos(u8, t.src, t.i, "-->") orelse return error.InvalidSvg) + 3;
                continue;
            }
            if (t.startsWith("?") or t.startsWith("!")) {
                // Prolog, processing instruction, doctype or CDATA: icons need none of them.
                if (t.startsWith("!DOCTYPE") and
                    std.mem.indexOfScalarPos(u8, t.src, t.i, '[') != null and
                    std.mem.indexOfScalarPos(u8, t.src, t.i, '[').? <
                        (std.mem.indexOfScalarPos(u8, t.src, t.i, '>') orelse t.src.len))
                {
                    return error.InvalidSvg; // internal subsets can declare entities
                }
                t.i = (std.mem.indexOfScalarPos(u8, t.src, t.i, '>') orelse return error.InvalidSvg) + 1;
                continue;
            }
            if (t.startsWith("/")) {
                t.i += 1;
                const name = t.readName() orelse return error.InvalidSvg;
                t.skipSpace();
                if (!t.eat('>')) return error.InvalidSvg;
                return .{ .close = name };
            }
            const name = t.readName() orelse return error.InvalidSvg;
            var attributes: std.ArrayList(Attribute) = .empty;
            while (true) {
                t.skipSpace();
                if (t.eat('>')) return .{ .open = .{ .name = name, .attributes = attributes.items, .empty = false } };
                if (t.startsWith("/>")) {
                    t.i += 2;
                    return .{ .open = .{ .name = name, .attributes = attributes.items, .empty = true } };
                }
                const key = t.readName() orelse return error.InvalidSvg;
                t.skipSpace();
                if (!t.eat('=')) return error.InvalidSvg;
                t.skipSpace();
                if (t.i >= t.src.len) return error.InvalidSvg;
                const quote = t.src[t.i];
                if (quote != '"' and quote != '\'') return error.InvalidSvg;
                t.i += 1;
                const end = std.mem.indexOfScalarPos(u8, t.src, t.i, quote) orelse return error.InvalidSvg;
                const raw = t.src[t.i..end];
                t.i = end + 1;
                if (attributes.items.len == max_attributes) return error.InvalidSvg;
                try attributes.append(arena, .{ .name = key, .value = try unescape(arena, raw) });
            }
        }
    }

    fn readName(t: *Tokenizer) ?[]const u8 {
        const start = t.i;
        while (t.i < t.src.len) : (t.i += 1) {
            const ch = t.src[t.i];
            if (!(std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == ':' or ch == '.')) break;
        }
        return if (t.i == start) null else t.src[start..t.i];
    }

    fn skipSpace(t: *Tokenizer) void {
        while (t.i < t.src.len and std.ascii.isWhitespace(t.src[t.i])) t.i += 1;
    }

    fn eat(t: *Tokenizer, ch: u8) bool {
        if (t.i >= t.src.len or t.src[t.i] != ch) return false;
        t.i += 1;
        return true;
    }

    fn startsWith(t: *const Tokenizer, prefix: []const u8) bool {
        return std.mem.startsWith(u8, t.src[t.i..], prefix);
    }
};

fn unescape(arena: Allocator, raw: []const u8) Error![]const u8 {
    if (std.mem.indexOfScalar(u8, raw, '&') == null) return raw;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] != '&') {
            try out.append(arena, raw[i]);
            i += 1;
            continue;
        }
        const semi = std.mem.indexOfScalarPos(u8, raw, i, ';') orelse return error.InvalidSvg;
        const entity = raw[i + 1 .. semi];
        const named = [_]struct { []const u8, u8 }{
            .{ "amp", '&' }, .{ "lt", '<' }, .{ "gt", '>' }, .{ "quot", '"' }, .{ "apos", '\'' },
        };
        for (named) |pair| {
            if (std.mem.eql(u8, entity, pair[0])) {
                try out.append(arena, pair[1]);
                break;
            }
        } else {
            if (entity.len < 2 or entity[0] != '#') return error.InvalidSvg;
            const code = if (entity[1] == 'x')
                std.fmt.parseInt(u21, entity[2..], 16)
            else
                std.fmt.parseInt(u21, entity[1..], 10);
            var buffer: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(code catch return error.InvalidSvg, &buffer) catch
                return error.InvalidSvg;
            try out.appendSlice(arena, buffer[0..n]);
        }
        i = semi + 1;
    }
    return out.items;
}
