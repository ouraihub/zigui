//! Borrowed inline syntax. Delimiter matching never consumes an incomplete streaming suffix.
const std = @import("std");
const Range = @import("root.zig").Range;

/// A matched inline expression. Raw HTML and unrecognized markup stay literal.
pub const Kind = enum {
    code,
    link,
    image,
    escape,
    strong,
    emphasis,
    strong_emphasis,
    strike,
    math,
    footnote,
};

/// Byte offsets into the iterator's source. Destinations are data, not navigation requests.
pub const Span = struct {
    kind: Kind,
    source: Range,
    text: Range,
    destination: ?Range = null,
};

/// Non-overlapping spans. Iterate a formatting span's text separately for nested styles.
pub const Iterator = struct {
    bytes: []const u8,
    start: usize,
    end: usize,
    cursor: usize,

    /// Borrow a fragment, for instance one table cell, with fragment-relative ranges.
    pub fn init(bytes: []const u8) Iterator {
        return .{ .bytes = bytes, .start = 0, .end = bytes.len, .cursor = 0 };
    }

    /// Return only complete spans, preserving source offsets and opaque code contents.
    pub fn next(self: *Iterator) ?Span {
        while (self.token()) |open| {
            switch (open.kind) {
                .link, .code, .escape, .image, .math, .footnote => return open,
                else => {},
            }
            const bytes = self.bytes[0..self.end];
            const marker = bytes[open.source.start];
            if (self.cursor == self.end or std.ascii.isWhitespace(bytes[self.cursor])) continue;
            if (marker == '_' and open.source.start > self.start and
                wordByte(bytes[open.source.start - 1])) continue;

            // A failed probe leaves any valid expressions in the suffix visible to next().
            var probe = self.*;
            while (probe.token()) |close| {
                if (close.kind != open.kind or bytes[close.source.start] != marker) continue;
                const end = close.source.start;
                if (std.ascii.isWhitespace(bytes[end - 1])) break;
                if (marker == '_' and probe.cursor < self.end and wordByte(bytes[probe.cursor]))
                    break;
                self.cursor = probe.cursor;
                return span(open.kind, open.source.start, self.cursor, open.source.end, end);
            }
        }
        return null;
    }

    // Formatting tokens here are single delimiter runs. Code and links consume their
    // entire syntax so markers in a URL or a literal example cannot close an outer run.
    fn token(self: *Iterator) ?Span {
        const bytes = self.bytes[0..self.end];
        while (self.cursor < bytes.len) {
            const at = self.cursor;
            self.cursor += 1;
            if (bytes[at] == '$' or bytes[at] == '\\') {
                if (formula(bytes, at)) |result| {
                    self.cursor = result.source.end;
                    return result;
                }
                if (bytes[at] == '$') {
                    while (self.cursor < bytes.len and bytes[self.cursor] == '$') self.cursor += 1;
                    continue;
                }
            }
            switch (bytes[at]) {
                '\\' => {
                    if (self.cursor == bytes.len) continue;
                    const ch = bytes[self.cursor];
                    if (ch < '!' or ch > '~' or std.ascii.isAlphanumeric(ch)) continue;
                    self.cursor += 1;
                    return span(.escape, at, self.cursor, at + 1, self.cursor);
                },
                '*', '_', '~' => |marker| {
                    while (self.cursor < bytes.len and bytes[self.cursor] == marker)
                        self.cursor += 1;
                    const size = self.cursor - at;
                    const kind: Kind = if (marker == '~') switch (size) {
                        2 => .strike,
                        else => continue,
                    } else switch (size) {
                        1 => .emphasis,
                        2 => .strong,
                        3 => .strong_emphasis,
                        else => continue,
                    };
                    return span(kind, at, self.cursor, at, self.cursor);
                },
                '`' => {
                    while (self.cursor < bytes.len and bytes[self.cursor] == '`') self.cursor += 1;
                    const size = self.cursor - at;
                    if (size > 32) continue;
                    const end = codeEnd(bytes, self.cursor, size) orelse continue;
                    self.cursor = end + size;
                    const content = bytes[at + size .. end];
                    const trim = content.len > 1 and content[0] == ' ' and
                        content[content.len - 1] == ' ' and
                        std.mem.indexOfNone(u8, content, " ") != null;
                    const pad: usize = @intFromBool(trim);
                    return span(.code, at, self.cursor, at + size + pad, end - pad);
                },
                '[', '!' => {
                    const result = link(bytes, at) orelse note(bytes, at) orelse continue;
                    self.cursor = result.source.end;
                    return result;
                },
                '<' => {
                    const rest = bytes[at + 1 ..];
                    if (!std.mem.startsWith(u8, rest, "https://") and
                        !std.mem.startsWith(u8, rest, "http://")) continue;
                    const end = std.mem.indexOfAny(u8, rest, "<> \t\r\n") orelse continue;
                    if (rest[end] != '>') continue;
                    self.cursor += end + 1;
                    var result = span(.link, at, self.cursor, at + 1, self.cursor - 1);
                    result.destination = result.text;
                    return result;
                },
                else => {},
            }
        }
        return null;
    }
};

/// A complete reference; ASCII spaces, newlines and nested brackets are not label bytes.
pub fn note(bytes: []const u8, at: usize) ?Span {
    if (!std.mem.startsWith(u8, bytes[at..], "[^")) return null;
    const begin = at + 2;
    for (bytes[begin..@min(bytes.len, begin + 257)], begin..) |ch, i| {
        if (ch == ']' and i > begin) return span(.footnote, at, i + 1, begin, i);
        if (ch <= ' ' or ch == '[' or ch == ']') break;
    }
    return null;
}

/// Only matched math is opaque. Never let a price eat the next price, or let
/// an opening delimiter search across unrelated lines or code spans.
pub fn formula(bytes: []const u8, at: usize) ?Span {
    const rest = bytes[at..];
    // GitHub's backtick-wrapped inline formula, distinct from ordinary code spans.
    if (std.mem.startsWith(u8, rest, "$`")) {
        const body = rest[2..@min(rest.len, 4100)];
        const end = std.mem.indexOfAny(u8, body, "`\r\n") orelse return null;
        if (end == 0 or !std.mem.startsWith(u8, body[end..], "`$")) return null;
        return span(.math, at, at + end + 4, at + 2, at + 2 + end);
    }
    const close: []const u8 = if (rest[0] == '$') blk: {
        if (std.mem.startsWith(u8, rest, "$$$")) return null;
        break :blk if (std.mem.startsWith(u8, rest, "$$")) "$$" else "$";
    } else if (std.mem.startsWith(u8, rest, "\\("))
        "\\)"
    else if (std.mem.startsWith(u8, rest, "\\["))
        "\\]"
    else
        return null;
    const start = at + close.len;
    if (start == bytes.len or (close.len == 1 and std.ascii.isWhitespace(bytes[start])))
        return null;
    var pos = start;
    while (pos < bytes.len and pos - start <= 4096) : (pos += 1) {
        if (std.mem.startsWith(u8, bytes[pos..], close)) {
            if (pos == start) return null;
            const end = pos + close.len;
            if (close.len == 1 and (std.ascii.isWhitespace(bytes[pos - 1]) or
                (end < bytes.len and (std.ascii.isDigit(bytes[end]) or bytes[end] == '$'))))
                return null;
            return span(.math, at, end, start, pos);
        }
        switch (bytes[pos]) {
            '\n', '\r', '`' => return null,
            '\\' => if (pos + 1 < bytes.len) {
                pos += 1;
            },
            else => {},
        }
    }
    return null;
}

fn wordByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte >= 0x80;
}

fn span(kind: Kind, start: usize, end: usize, left: usize, right: usize) Span {
    return .{
        .kind = kind,
        .source = .{ .start = start, .end = end },
        .text = .{ .start = left, .end = right },
    };
}

/// First equal-length closing run, shared with table-cell splitting.
pub fn codeEnd(bytes: []const u8, from: usize, size: usize) ?usize {
    var pos = from;
    while (std.mem.indexOfScalarPos(u8, bytes, pos, '`')) |at| {
        pos = at + 1;
        while (pos < bytes.len and bytes[pos] == '`') pos += 1;
        if (pos - at == size) return at;
    }
    return null;
}

// Inline destinations may contain balanced parentheses and an optional quoted title.
fn link(bytes: []const u8, start: usize) ?Span {
    const image = bytes[start] == '!';
    const bracket = start + @as(usize, @intFromBool(image));
    if (bracket == bytes.len or bytes[bracket] != '[') return null;
    const end = std.mem.indexOfAnyPos(u8, bytes, bracket + 1, "[]\n") orelse return null;
    if (bytes[end] != ']' or end + 1 == bytes.len or bytes[end + 1] != '(') return null;
    var pos = end + 2;
    const angled = pos < bytes.len and bytes[pos] == '<';
    if (angled) pos += 1;
    const dest = pos;
    var depth: usize = 0;
    while (pos < bytes.len) : (pos += 1) {
        const ch = bytes[pos];
        if (ch == '\r' or ch == '\n' or ch == '[') return null;
        if (ch == '\\' and pos + 1 < bytes.len) {
            pos += 1;
            continue;
        }
        if (angled) {
            if (ch == '>') break;
        } else if (ch == '(') {
            depth += 1;
        } else if (ch == ')') {
            if (depth == 0) break;
            depth -= 1;
        } else if (std.ascii.isWhitespace(ch)) break;
    }
    if (depth != 0 or pos == bytes.len) return null;
    const destination: Range = .{ .start = dest, .end = pos };
    if (angled) pos += 1;
    if (pos < bytes.len and bytes[pos] == ' ') {
        while (pos < bytes.len and bytes[pos] == ' ') pos += 1;
        if (pos < bytes.len and (bytes[pos] == '"' or bytes[pos] == '\'')) {
            const quote = bytes[pos];
            pos += 1;
            while (pos < bytes.len and bytes[pos] != quote) : (pos += 1) {
                if (bytes[pos] == '\n' or bytes[pos] == '[') return null;
            }
            if (pos == bytes.len) return null;
            pos += 1;
        }
    }
    if (pos == bytes.len or bytes[pos] != ')') return null;
    var result = span(if (image) .image else .link, start, pos + 1, bracket + 1, end);
    result.destination = destination;
    return result;
}
