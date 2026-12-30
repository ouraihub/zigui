//! Half-open byte ranges in valid UTF-8. A CRLF is one cursor step.
const std = @import("std");

pub const Range = struct {
    start: usize,
    end: usize,

    pub fn between(a: usize, b: usize) Range {
        return .{ .start = @min(a, b), .end = @max(a, b) };
    }

    pub fn valid(r: Range, source: []const u8) bool {
        return r.start <= r.end and isBoundary(source, r.start) and isBoundary(source, r.end);
    }
};

pub fn isBoundary(s: []const u8, at: usize) bool {
    return at == s.len or (at < s.len and s[at] & 0xc0 != 0x80 and
        !(at > 0 and s[at] == '\n' and s[at - 1] == '\r'));
}

pub fn previous(s: []const u8, at: usize) usize {
    var i = @min(at, s.len) -| 1;
    while (i > 0 and s[i] & 0xc0 == 0x80) i -= 1;
    if (i > 0 and s[i] == '\n' and s[i - 1] == '\r') i -= 1;
    return i;
}

pub fn next(s: []const u8, at: usize) usize {
    if (at >= s.len) return s.len;
    if (std.mem.startsWith(u8, s[at..], "\r\n")) return at + 2;
    var i = at + 1;
    while (i < s.len and s[i] & 0xc0 == 0x80) i += 1;
    return i;
}

/// Clamp an input offset back to a legal byte boundary.
pub fn floor(text: []const u8, requested: usize) usize {
    var at = @min(text.len, requested);
    while (!isBoundary(text, at)) at -= 1;
    return at;
}
