//! Adapted from zigui/app/autocode/shell/editor/markdown_mermaid_parse_text.zig.
//! A single physical line. Separators and comments only have meaning outside labels.
const std = @import("std");
const Text = []const u8;

pub const Cursor = struct {
    rest: Text,
    arena: std.mem.Allocator,

    pub fn starts(c: Cursor, prefix: Text) bool {
        return std.mem.startsWith(u8, c.rest, prefix);
    }

    pub fn take(c: *Cursor, prefix: Text) bool {
        c.rest = std.mem.cutPrefix(u8, c.rest, prefix) orelse return false;
        return true;
    }

    pub fn space(c: *Cursor) void {
        c.rest = std.mem.trimStart(u8, c.rest, " \t");
    }

    pub fn done(c: Cursor) bool {
        return c.rest.len == 0 or c.starts(";") or c.starts("%%");
    }

    pub fn keyword(c: *Cursor, word: Text) bool {
        if (!c.starts(word)) return false;
        const tail = c.rest[word.len..];
        if (tail.len > 0 and std.mem.indexOfScalar(u8, " \t;", tail[0]) == null and
            !std.mem.startsWith(u8, tail, "%%")) return false;
        c.rest = tail;
        c.space();
        return true;
    }

    pub fn id(c: *Cursor) !Text {
        const start = c.rest;
        if (start.len == 0 or !wordByte(start[0])) return error.Invalid;
        c.rest = start[1..];
        while (c.rest.len > 0) {
            if (!wordByte(c.rest[0])) {
                if ((c.rest[0] != '-' and c.rest[0] != '.') or c.rest.len < 2 or
                    !wordByte(c.rest[1])) break;
            }
            c.rest = c.rest[1..];
        }
        const name = start[0 .. start.len - c.rest.len];
        if (name.len > 256) return error.TooLarge;
        return name;
    }

    pub fn quoted(c: Cursor) bool {
        return c.starts("\"") or c.starts("'");
    }

    pub fn quote(c: *Cursor) !Text {
        const body = c.rest[1..];
        const end = std.mem.indexOfScalar(u8, body, c.rest[0]) orelse return error.Invalid;
        c.rest = body[end + 1 ..];
        return decode(c.arena, body[0..end]);
    }

    pub fn enclosed(c: *Cursor, close: Text) !Text {
        c.space();
        if (c.quoted()) {
            const label = try c.quote();
            c.space();
            if (!c.take(close)) return error.Invalid;
            return label;
        }
        const end = std.mem.indexOf(u8, c.rest, close) orelse return error.Invalid;
        const raw = std.mem.trimEnd(u8, c.rest[0..end], " \t");
        // Do not reinterpret nested or unsupported shape delimiters as box text.
        if (std.mem.indexOfAny(u8, raw, "[]{}\"") != null or
            ((close[0] == ')' or close.len == 2) and std.mem.indexOfAny(u8, raw, "()") != null))
            return error.Invalid;
        c.rest = c.rest[end + close.len ..];
        return decode(c.arena, raw);
    }

    pub fn inlineLabel(c: *Cursor, tail: Text) !Text {
        const start = c.rest;
        while (!c.starts(tail)) {
            if (c.done() or c.starts("--") or c.starts("==") or c.starts(".->") or
                std.mem.indexOfScalar(u8, "|\"[]{}", c.rest[0]) != null) return error.Invalid;
            if (entityLength(c.rest)) |len| {
                c.rest = c.rest[len..];
            } else {
                c.rest = c.rest[1..];
            }
        }
        return decode(c.arena, std.mem.trimEnd(u8, start[0 .. start.len - c.rest.len], " \t"));
    }
};

fn wordByte(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_' or ch >= 0x80;
}

// Bound the lookahead even for runs of literal ampersands. Recognize both HTML
// numeric references and Mermaid's #quot; / #9829; spelling.
fn entityLength(s: Text) ?usize {
    if (s[0] != '&' and s[0] != '#') return null;
    const limit = @min(s.len, 16);
    var i: usize = if (std.mem.startsWith(u8, s, "&#")) 2 else 1;
    const first = i;
    while (i < limit and std.ascii.isAlphanumeric(s[i])) i += 1;
    return if (i != first and i < limit and s[i] == ';') i + 1 else null;
}

fn entity(s: Text) !u21 {
    const name = s[1 .. s.len - 1];
    const named = [_]struct { Text, u21 }{
        .{ "amp", '&' },  .{ "lt", '<' },    .{ "gt", '>' },
        .{ "quot", '"' }, .{ "apos", '\'' }, .{ "nbsp", 0xa0 },
    };
    for (named) |pair| if (std.mem.eql(u8, name, pair[0])) return pair[1];
    const digits = if (s[0] == '#') name else std.mem.cutPrefix(u8, name, "#") orelse
        return error.Unsupported;
    const hex = digits[0] == 'x' or digits[0] == 'X';
    const cp = if (hex)
        try std.fmt.parseInt(u21, digits[1..], 16)
    else
        try std.fmt.parseInt(u21, digits, 10);
    if (cp < ' ' or cp == 127 or cp > 0x10ffff) return error.Invalid;
    return cp;
}

/// Return a borrowed slice unless an actual substitution is required. Output is
/// plain text, never HTML, and substitutions are not recursively interpreted.
fn decode(arena: std.mem.Allocator, raw: Text) !Text {
    if (raw.len > 2048) return error.TooLarge;
    if (std.mem.trim(u8, raw, " \t").len == 0) return error.Invalid;
    var output: ?[]u8 = null;
    var written: usize = 0;
    var i: usize = 0;
    while (i < raw.len) {
        const s = raw[i..];
        var len: usize = 1;
        var cp: ?u21 = null;
        if (s[0] == '<') {
            for ([_]Text{ "<br>", "<br/>", "<br />" }) |br| {
                if (std.ascii.startsWithIgnoreCase(s, br)) {
                    len = br.len;
                    cp = '\n';
                    break;
                }
            } else if (s.len > 1 and (std.ascii.isAlphabetic(s[1]) or
                std.mem.indexOfScalar(u8, "/!?", s[1]) != null)) return error.Unsupported;
        } else if (entityLength(s)) |n| {
            cp = try entity(s[0..n]);
            len = n;
        } else if (s[0] == '`') return error.Unsupported;
        if (cp) |value| {
            if (output == null) {
                output = try arena.alloc(u8, raw.len);
                @memcpy(output.?[0..i], raw[0..i]);
            }
            written += try std.unicode.utf8Encode(value, output.?[written..]);
        } else {
            if (output) |out| out[written] = s[0];
            written += 1;
        }
        i += len;
    }
    return if (output) |out| out[0..written] else raw;
}
