//! Rust/globset-style workspace patterns and slash-sensitive Git wildmatch rules.
const std = @import("std");
const builtin = @import("builtin");

pub fn any(patterns: []const []const u8, path: []const u8) bool {
    for (patterns) |pattern| if (settingsMatch(pattern, path)) return true;
    return false;
}

/// Inclusion prefixes keep explicitly targeted ancestors eager and visible.
pub fn includesDirectory(patterns: []const []const u8, path: []const u8) bool {
    for (patterns) |pattern| {
        if (settingsMatch(pattern, path)) return true;
        for (pattern, 0..) |ch, i| {
            if (i != 0 and separator(ch) and settingsMatch(pattern[0..i], path)) return true;
        }
    }
    return false;
}

fn separator(ch: u8) bool {
    return ch == '/' or (builtin.os.tag == .windows and ch == '\\');
}

fn settingsMatch(source: []const u8, path: []const u8) bool {
    if (source.len == 0 or source.len > 1024 or path.len == 0) return false;
    var pattern: [1024]u8 = undefined;
    for (source, 0..) |ch, i| pattern[i] = if (separator(ch)) '/' else ch;
    const literal = std.mem.trimEnd(u8, pattern[0..source.len], "/");
    if (literal.len != 0 and (std.mem.eql(u8, path, literal) or
        (std.mem.startsWith(u8, path, literal) and path[literal.len] == '/') or
        (std.mem.endsWith(u8, path, literal) and path[path.len - literal.len - 1] == '/'))) return true;
    var budget: usize = 16_384;
    return alternatives(pattern[0..source.len], path, &budget, 0);
}

fn alternatives(pattern: []const u8, path: []const u8, budget: *usize, depth: usize) bool {
    if (depth == 16 or budget.* == 0) return false;
    budget.* -= 1;
    var open: ?usize = null;
    var nesting: usize = 0;
    var start: usize = 0;
    var i: usize = 0;
    while (i < pattern.len) : (i += 1) {
        switch (pattern[i]) {
            '\\' => i += 1,
            '[' => i = (class(pattern[i..], 0) orelse return false).len + i - 1,
            '{' => {
                if (open == null) {
                    open = i;
                    start = i + 1;
                }
                nesting += 1;
            },
            '}', ',' => if (open != null) {
                if (nesting == 1) {
                    var end = i;
                    var inner: usize = 0;
                    while (end < pattern.len) : (end += 1) switch (pattern[end]) {
                        '\\' => end += 1,
                        '[' => end = (class(pattern[end..], 0) orelse return false).len + end - 1,
                        '{' => inner += 1,
                        '}' => if (inner == 0) break else {
                            inner -= 1;
                        },
                        else => {},
                    };
                    if (end >= pattern.len) return false;
                    const prefix_len = open.?;
                    var branch: [1024]u8 = undefined;
                    @memcpy(branch[0..prefix_len], pattern[0..prefix_len]);
                    @memcpy(branch[prefix_len..][0 .. i - start], pattern[start..i]);
                    @memcpy(branch[prefix_len + i - start ..][0 .. pattern.len - end - 1], pattern[end + 1 ..]);
                    if (alternatives(branch[0 .. prefix_len + i - start + pattern.len - end - 1], path, budget, depth + 1)) return true;
                    if (pattern[i] == '}') return false;
                    start = i + 1;
                } else if (pattern[i] == '}') {
                    nesting -= 1;
                }
            },
            else => {},
        }
    }
    return open == null and match(pattern, path, .settings, budget, true);
}

const Mode = enum { settings, git };

fn match(pattern: []const u8, path: []const u8, mode: Mode, budget: *usize, component_start: bool) bool {
    var p: usize = 0;
    var s: usize = 0;
    while (p < pattern.len) : (p += 1) {
        if (budget.* == 0) return false;
        budget.* -= 1;
        const ch = pattern[p];
        if (ch == '*') {
            var end = p + 1;
            while (end < pattern.len and pattern[end] == '*') end += 1;
            const recursive = end - p >= 2 and (if (p == 0) component_start else pattern[p - 1] == '/') and
                (end == pattern.len or pattern[end] == '/');
            const crosses_slash = recursive or mode == .settings;
            if (recursive and end < pattern.len) {
                if (match(pattern[end + 1 ..], path[s..], mode, budget, true)) return true;
                for (path[s..], s..) |byte, j| {
                    if (byte == '/' and match(pattern[end + 1 ..], path[j + 1 ..], mode, budget, true)) return true;
                    if (budget.* == 0) return false;
                }
                return false;
            }
            if (end == pattern.len) return crosses_slash or std.mem.indexOfScalar(u8, path[s..], '/') == null;
            while (true) {
                if (match(pattern[end..], path[s..], mode, budget, false)) return true;
                if (budget.* == 0 or s == path.len or (!crosses_slash and path[s] == '/')) return false;
                s += 1;
            }
        }
        if (s == path.len) return mode == .settings and ch == '/' and
            (p + 1 == pattern.len or std.mem.eql(u8, pattern[p + 1 ..], "**"));
        switch (ch) {
            '?' => if (mode == .git and path[s] == '/') return false,
            '[' => {
                if (mode == .git and path[s] == '/') return false;
                const result = class(pattern[p..], path[s]) orelse return false;
                if (!result.found) return false;
                p += result.len - 1;
            },
            '\\' => {
                p += 1;
                if (p == pattern.len or path[s] != pattern[p]) return false;
            },
            else => if (path[s] != ch) return false,
        }
        s += 1;
    }
    return s == path.len;
}

fn class(pattern: []const u8, ch: u8) ?struct { found: bool, len: usize } {
    const negate = pattern.len > 1 and (pattern[1] == '!' or pattern[1] == '^');
    const first: usize = if (negate) 2 else 1;
    var i = first;
    var found = false;
    while (i < pattern.len) : (i += 1) {
        if (i != first and pattern[i] == ']') return .{ .found = found != negate, .len = i + 1 };
        var low = pattern[i];
        if (low == '\\' and i + 1 < pattern.len) {
            i += 1;
            low = pattern[i];
        }
        if (i + 2 < pattern.len and pattern[i + 1] == '-' and pattern[i + 2] != ']') {
            found = found or (ch >= low and ch <= pattern[i + 2]);
            i += 2;
        } else {
            found = found or ch == low;
        }
    }
    return null;
}

pub const Ignore = struct {
    parent: ?*const Ignore,
    base_len: usize,
    bytes: []const u8,

    pub fn decision(self: *const Ignore, path: []const u8, name: []const u8, directory: bool) ?bool {
        var layer: ?*const Ignore = self;
        while (layer) |rules| : (layer = rules.parent) {
            const relative = path[if (rules.base_len > 0) rules.base_len + 1 else 0..];
            const bytes = if (std.mem.startsWith(u8, rules.bytes, "\xef\xbb\xbf")) rules.bytes[3..] else rules.bytes;
            var lines = std.mem.splitBackwardsScalar(u8, bytes, '\n');
            while (lines.next()) |raw| {
                var pattern = std.mem.trimEnd(u8, raw, "\r");
                while (pattern.len > 0 and pattern[pattern.len - 1] == ' ') {
                    var slash = pattern.len - 1;
                    while (slash > 0 and pattern[slash - 1] == '\\') slash -= 1;
                    if ((pattern.len - 1 - slash) % 2 != 0) break;
                    pattern = pattern[0 .. pattern.len - 1];
                }
                if (pattern.len == 0 or pattern[0] == '#') continue;
                const negate = pattern[0] == '!';
                if (negate) pattern = pattern[1..];
                if (pattern.len == 0 or pattern.len > 1024) continue;
                if (pattern[pattern.len - 1] == '/') {
                    if (!directory) continue;
                    pattern = pattern[0 .. pattern.len - 1];
                }
                const anchored = std.mem.indexOfScalar(u8, pattern, '/') != null;
                if (std.mem.startsWith(u8, pattern, "/")) pattern = pattern[1..];
                var budget: usize = 16_384;
                if (pattern.len != 0 and match(pattern, if (anchored) relative else name, .git, &budget, true)) return !negate;
            }
        }
        return null;
    }

    fn ignored(self: *const Ignore, path: []const u8, name: []const u8, directory: bool) bool {
        return self.decision(path, name, directory) orelse false;
    }
};

test "workspace globs and Git patterns differ on separators and anchoring" {
    const t = std.testing;
    try t.expect(any(&.{ "**/.git", "src/*.{zig,{c,h}}", "data/[!0-3].csv" }, "src/nested/a.h"));
    try t.expect(any(&.{"**/.git"}, ".git"));
    try t.expect(any(&.{"vendor/**"}, "vendor"));
    try t.expect(!any(&.{"data/[!0-3].csv"}, "data/2.csv"));
    const rules: Ignore = .{ .parent = null, .base_len = 0, .bytes = "# comment\n*.tmp\n!keep.tmp\n/one/*\ncache/\n\\#literal\nfoo\\ \n" };
    try t.expect(rules.ignored("a/drop.tmp", "drop.tmp", false));
    try t.expect(!rules.ignored("a/keep.tmp", "keep.tmp", false));
    try t.expect(!rules.ignored("one/sub/file", "file", false));
    try t.expect(rules.ignored("one/sub", "sub", true));
    try t.expect(!rules.ignored("a/cache", "cache", false));
    try t.expect(rules.ignored("a/#literal", "#literal", false));
    try t.expect(rules.ignored("foo ", "foo ", false));
}
