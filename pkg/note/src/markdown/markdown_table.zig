//! Grammar for the rectangular table subset shared by preview and commands.
const std = @import("std");
const mem = std.mem;

pub const Align = enum { default, left, center, right };
pub const padding = " \t";

fn inner(line: []const u8) []const u8 {
    var s = mem.trim(u8, line, padding ++ "\r");
    if (s.len > 0 and s[0] == '|') s = s[1..];
    if (s.len > 0 and s[s.len - 1] == '|') s = s[0 .. s.len - 1];
    return s;
}

pub fn cells(line: []const u8) mem.SplitIterator(u8, .scalar) {
    return mem.splitScalar(u8, inner(line), '|');
}

/// A pipe is required even for one column. Escaped pipes and block starts
/// aren't cell separators in this simple grammar.
pub fn columns(line: []const u8) usize {
    const s = mem.trimStart(u8, line, " ");
    if (s.len == 0 or line.len - s.len > 3 or s[0] == '\t' or s[0] == '>' or
        mem.startsWith(u8, s, "```") or mem.startsWith(u8, s, "~~~")) return 0;
    const heading = mem.trimStart(u8, s, "#");
    if (s.len - heading.len > 0 and s.len - heading.len <= 6 and
        heading.len > 0 and space(heading[0])) return 0;
    if (s.len >= 2 and space(s[1]) and mem.indexOfScalar(u8, "-+*", s[0]) != null and
        mem.indexOfScalar(u8, s, '|') == null) return 0;
    var digits: usize = 0;
    while (digits < @min(9, s.len) and std.ascii.isDigit(s[digits])) digits += 1;
    if (digits > 0 and digits + 1 < s.len and (s[digits] == '.' or s[digits] == ')') and space(s[digits + 1])) return 0;
    if (mem.indexOfScalar(u8, s, '|') == null or mem.indexOf(u8, s, "\\|") != null) return 0;
    return mem.countScalar(u8, inner(s), '|') + 1;
}

fn space(c: u8) bool {
    return c == ' ' or c == '\t';
}

pub fn alignment(cell: []const u8) ?Align {
    const s = mem.trim(u8, cell, padding);
    if (s.len == 0) return null;
    const left = s[0] == ':';
    const right = s[s.len - 1] == ':';
    const start: usize = @intFromBool(left);
    const end = s.len - @intFromBool(right);
    if (start >= end or mem.trim(u8, s[start..end], "-").len != 0) return null;
    return if (left) (if (right) .center else .left) else (if (right) .right else .default);
}

pub fn isDivider(line: []const u8, count: usize) bool {
    if (count == 0 or columns(line) != count) return false;
    var parts = cells(line);
    while (parts.next()) |cell| if (alignment(cell) == null) return false;
    return true;
}
