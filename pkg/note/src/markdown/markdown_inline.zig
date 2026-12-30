//! Ink's inline Markdown subset. Match offsets are local to the borrowed source.
const std = @import("std");
const mem = std.mem;

pub const max_nesting = 32;

pub const Mark = enum {
    bold,
    italic,
    both,
    strike,
    code,
    highlight,
    text_color,
    highlight_color,
    underline,
    math,
    subscript,
    superscript,
    comment,
    image,
    link,

    pub fn isStyle(m: Mark) bool {
        return switch (m) {
            .comment, .image, .link => false,
            else => true,
        };
    }
};

pub const Pair = struct { open: []const u8, close: []const u8 };

pub fn pair(mark: Mark) Pair {
    const open: []const u8 = switch (mark) {
        .bold => "**",
        .italic => "*",
        .both => "***",
        .strike => "~~",
        .code => "`",
        .highlight => "==",
        .text_color => Channel.foreground.prefix(),
        .highlight_color => Channel.background.prefix(),
        .underline => "<u>",
        .math => "$",
        // Markdown extension syntax; only the underline spelling is established in Inkora.
        .subscript => "~",
        .superscript => "^",
        .comment => "<!--",
        .image => "![",
        .link => "[",
    };
    const close = switch (mark) {
        .underline => "</u>",
        .text_color => Channel.foreground.close(),
        .highlight_color => Channel.background.close(),
        .comment => "-->",
        .image, .link => "]",
        else => open,
    };
    return .{ .open = open, .close = close };
}

pub const Match = struct {
    mark: Mark,
    start: usize,
    body_start: usize,
    body_end: usize,
    end: usize,
    rgb: u24 = 0,

    pub fn nested(m: Match) bool {
        return switch (m.mark) {
            .code, .math, .subscript, .superscript, .comment, .image => false,
            else => true,
        };
    }
};

pub fn escape(s: []const u8, i: usize) bool {
    return s[i] == '\\' and i + 1 < s.len and std.ascii.isPunctuation(s[i + 1]);
}

/// Match a complete construct at `i` on one line, not just two coincidentally
/// adjacent markers. Callers scan left-to-right and skip escape sequences.
pub fn match(s: []const u8, i: usize) ?Match {
    return matchImpl(s, i, true);
}

fn matchImpl(s: []const u8, i: usize, shared_close: bool) ?Match {
    const mark: Mark = switch (s[i]) {
        '*', '_' => switch (run(s, i)) {
            1 => .italic,
            2 => .bold,
            3 => .both,
            else => return null,
        },
        '~' => switch (run(s, i)) {
            1 => .subscript,
            2 => .strike,
            else => return null,
        },
        '$' => if (run(s, i) == 1) .math else return null,
        '^' => if (run(s, i) == 1) .superscript else return null,
        '=' => if (run(s, i) == 2) .highlight else return null,
        '`' => .code,
        '<' => markForTag(s[i..]) orelse return null,
        '[' => .link,
        '!' => if (mem.startsWith(u8, s[i..], "![")) .image else return null,
        else => return null,
    };
    var p = pair(mark);
    if (s[i] == '_') p = .{ .open = "___"[0..p.open.len], .close = "___"[0..p.close.len] };
    if (mark == .code) p = .{ .open = s[i..][0..run(s, i)], .close = s[i..][0..run(s, i)] };
    const channel: ?Channel = switch (mark) {
        .text_color => .foreground,
        .highlight_color => .background,
        else => null,
    };
    const tag = if (channel) |color| opening(s[i..], color) orelse return null else null;
    const from = i + if (tag) |open| open.len else p.open.len;
    // ponytail: cap lookahead on long/malformed lines. The rest stays visibly literal.
    const limit = @min(s.len, from + 16 * 1024);
    if (mark == .image or mark == .link) return linkMatch(s[0..limit], i, from, mark);
    if (mark == .comment) {
        const close = mem.indexOfPos(u8, s[0..limit], from, p.close) orelse return null;
        return .{ .mark = mark, .start = i, .body_start = from, .body_end = close, .end = close + p.close.len };
    }
    const symmetric_run = s[i] != '<';
    if (symmetric_run and s[i] != '`' and (from == s.len or std.ascii.isWhitespace(s[from]))) return null;
    if (s[i] == '_' and i > 0 and std.ascii.isAlphanumeric(s[i - 1])) return null;
    var depth: usize = 1;
    var j = from;
    while (j < limit) {
        if (mark != .code and escape(s, j)) {
            j += 2;
            continue;
        }
        if (mark != .code and mark != .math and (s[j] == '`' or (shared_close and
            (s[j] == '$' or s[j] == '[' or s[j] == '!' or mem.startsWith(u8, s[j..], "<!--")))))
        {
            if (matchImpl(s, j, false)) |literal| {
                j = literal.end;
                continue;
            }
        }
        if (mem.startsWith(u8, s[j..], p.close)) {
            const n = if (symmetric_run) run(s, j) else p.close.len;
            const word_end = s[i] != '_' or j + n == s.len or !std.ascii.isAlphanumeric(s[j + n]);
            // The trailing run in **bold *italic*** closes both styles, if
            // its leading bytes actually close a nested emphasis span.
            const shared = shared_close and n == 3 and p.close.len < 3 and (s[i] == '*' or s[i] == '_') and
                sharedClose(s, from, j, s[i], 3 - p.close.len);
            if ((n == p.close.len or shared) and word_end and (mark == .code or !symmetric_run or (j > from and !std.ascii.isWhitespace(s[j - 1])))) {
                depth -= 1;
                if (depth == 0) return .{
                    .mark = mark,
                    .start = i,
                    .body_start = from,
                    .body_end = j + (n - p.close.len),
                    .end = j + n,
                    .rgb = if (tag) |open| open.value else 0,
                };
            }
            j += n;
        } else if (!symmetric_run and mem.startsWith(u8, s[j..], p.open)) {
            const len = if (channel) |color| blk: {
                const open = opening(s[j..], color) orelse {
                    j += 1;
                    continue;
                };
                break :blk open.len;
            } else p.open.len;
            depth += 1;
            j += len;
        } else j += if (symmetric_run and s[j] == s[i]) run(s, j) else 1;
    }
    return null;
}

fn markForTag(s: []const u8) ?Mark {
    if (mem.startsWith(u8, s, "<u>")) return .underline;
    if (mem.startsWith(u8, s, "<!--")) return .comment;
    if (mem.startsWith(u8, s, Channel.foreground.prefix())) return .text_color;
    if (mem.startsWith(u8, s, Channel.background.prefix())) return .highlight_color;
    return null;
}

fn sharedClose(s: []const u8, from: usize, close: usize, ch: u8, count: usize) bool {
    var i = from;
    while (i < close) {
        if (escape(s, i)) {
            i += 2;
            continue;
        }
        if (s[i] == ch and run(s, i) == count) {
            if (matchImpl(s[0 .. close + count], i, false)) |nested| {
                if (nested.end == close + count) return true;
                i = nested.end;
                continue;
            }
        }
        if (s[i] == '`') if (matchImpl(s[0..close], i, false)) |code| {
            i = code.end;
            continue;
        };
        i = literalEnd(s, i);
    }
    return false;
}

fn run(s: []const u8, i: usize) usize {
    var end = i + 1;
    while (end < s.len and s[end] == s[i]) end += 1;
    return end - i;
}

fn linkMatch(s: []const u8, i: usize, from: usize, mark: Mark) ?Match {
    var depth: usize = 0;
    var j = from;
    while (j < s.len) : (j += 1) {
        if (escape(s, j)) {
            j += 1;
            continue;
        }
        if (s[j] == '[') depth += 1;
        if (s[j] == ']') {
            if (depth == 0) break;
            depth -= 1;
        }
    }
    if (!mem.startsWith(u8, s[j..], "](")) return null;
    const label_end = j;
    j += 2;
    while (j < s.len) : (j += 1) {
        if (escape(s, j)) {
            j += 1;
            continue;
        }
        if (s[j] == '(') depth += 1;
        if (s[j] == ')') {
            if (depth == 0) return .{ .mark = mark, .start = i, .body_start = from, .body_end = label_end, .end = j + 1 };
            depth -= 1;
        }
    }
    return null;
}

/// Advance over a literal or unmatched delimiter run. Skipping a whole run
/// prevents treating a piece of `$$` or `~~` as a single-character marker.
pub fn literalEnd(s: []const u8, i: usize) usize {
    return if (mem.indexOfScalar(u8, "*_$~^=`", s[i]) != null) i + run(s, i) else i + 1;
}

const Break = struct { at: usize, bytes: []const u8, within: usize = 0 };

/// Keep paired delimiters on one line. At a body edge move the break outside;
/// inside, close and reopen the original spelling, innermost first.
pub fn lineBreak(a: mem.Allocator, s: []const u8, at: usize, newline: []const u8) !Break {
    var stack: [max_nesting]Match = undefined;
    var depth: usize = 0;
    var end = s.len;
    var i: usize = 0;
    while (i < at and depth < stack.len) {
        if (escape(s, i)) {
            i += 2;
            continue;
        }
        const m = match(s[0..end], i) orelse {
            i = literalEnd(s, i);
            continue;
        };
        if (at >= m.end) {
            i = m.end;
            continue;
        }
        switch (m.mark) {
            .bold, .italic, .both, .underline, .strike, .code, .highlight => {},
            else => break,
        }
        stack[depth] = m;
        depth += 1;
        if (!m.nested() or at <= m.body_start or at >= m.body_end) break;
        i = m.body_start;
        end = m.body_end;
    }
    var split = Break{ .at = at, .bytes = newline };
    while (depth > 0) : (depth -= 1) {
        const m = stack[depth - 1];
        if (split.at <= m.body_start) {
            split.at = m.start;
            split.within = at - m.start;
        } else if (split.at >= m.body_end) {
            split.at = m.end;
            split.within = 0;
        } else break;
    }
    if (depth == 0) return split;

    var parts: [2 * max_nesting + 1][]const u8 = undefined;
    parts[depth] = newline;
    for (stack[0..depth], 0..) |m, n| {
        parts[depth - n - 1] = s[m.body_end..m.end];
        parts[depth + n + 1] = s[m.start..m.body_start];
    }
    split.bytes = try mem.concat(a, u8, parts[0 .. 2 * depth + 1]);
    return split;
}

pub fn nextMath(s: []const u8, from: usize) ?Match {
    var i = from;
    while (i < s.len) {
        if (escape(s, i)) {
            i += 2;
            continue;
        }
        if (match(s, i)) |m| {
            if (m.mark == .math) return m;
            if (!m.nested()) {
                i = m.end;
                continue;
            }
        }
        i = literalEnd(s, i);
    }
    return null;
}

pub const Channel = enum {
    foreground,
    background,

    pub fn prefix(channel: Channel) []const u8 {
        return switch (channel) {
            .foreground => "<span style=\"color:#",
            .background => "<mark style=\"background-color:#",
        };
    }

    pub fn close(channel: Channel) []const u8 {
        return switch (channel) {
            .foreground => "</span>",
            .background => "</mark>",
        };
    }

    pub fn matches(channel: Channel, mark: Mark) bool {
        return switch (channel) {
            .foreground => mark == .text_color,
            .background => mark == .highlight_color or mark == .highlight,
        };
    }
};

const Open = struct { len: usize, value: u24 };

fn opening(text: []const u8, channel: Channel) ?Open {
    const prefix = channel.prefix();
    const end = prefix.len + 6;
    if (text.len < end + 2 or !mem.startsWith(u8, text, prefix) or
        !mem.startsWith(u8, text[end..], "\">")) return null;
    var value: u24 = 0;
    for (text[prefix.len..end]) |ch| {
        const digit = std.fmt.charToDigit(ch, 16) catch return null;
        value = (value << 4) | digit;
    }
    return .{ .len = end + 2, .value = value };
}
