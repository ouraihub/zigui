//! UAX #29 extended grapheme boundaries for the multiline editor.
const std = @import("std");
const ranges = @import("editor_grapheme_data.zig").ranges;
const Cp = enum(u4) { other, cr, lf, control, extend, zwj, regional_indicator, prepend, spacing_mark, l, v, t, lv, lvt };
const Indic = enum(u2) { none, consonant, extend, linker };

const Props = struct {
    cp: Cp = .other,
    pictographic: bool = false,
    indic: Indic = .none,
};

fn property(cp: u21) Props {
    if (cp < 0x80) return .{ .cp = switch (cp) {
        '\r' => .cr,
        '\n' => .lf,
        0...9, 11...12, 14...31, 127 => .control,
        else => .other,
    } };
    if (cp >= 0xac00 and cp <= 0xd7a3) return .{ .cp = if ((cp - 0xac00) % 28 == 0) .lv else .lvt };
    var lo: usize = 0;
    var hi: usize = ranges.len / 2;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const start = ranges[2 * mid];
        if (cp < @as(u21, @truncate(start))) {
            hi = mid;
        } else if (cp > ranges[2 * mid + 1]) {
            lo = mid + 1;
        } else return .{
            .cp = @fromBackingInt(@intCast(@as(u4, @truncate(start >> 21)))),
            .pictographic = start & (1 << 25) != 0,
            .indic = @fromBackingInt(@intCast(@as(u2, @truncate(start >> 26)))),
        };
    }
    return .{};
}

fn read(text: []const u8, at: *usize) Props {
    const len = std.unicode.utf8ByteSequenceLength(text[at.*]) catch 1;
    const cp = std.unicode.utf8Decode(text[at.*..][0..len]) catch unreachable;
    at.* += len;
    return property(cp);
}

fn control(cp: Cp) bool {
    return cp == .control or cp == .cr or cp == .lf;
}

/// The next boundary from `start`, which itself must be a grapheme boundary.
pub fn next(text: []const u8, start: usize) usize {
    if (start >= text.len) return text.len;
    var at = start;
    var left = read(text, &at);
    var pict = left.pictographic;
    var after_zwj = false;
    var indic = left.indic == .consonant;
    var linked = false;
    var odd_ri = left.cp == .regional_indicator;
    while (at < text.len) {
        const boundary = at;
        const right = read(text, &at);
        const joined = if (control(left.cp) or control(right.cp))
            left.cp == .cr and right.cp == .lf
        else
            (left.cp == .l and (right.cp == .l or right.cp == .v or right.cp == .lv or right.cp == .lvt)) or
                ((left.cp == .lv or left.cp == .v) and (right.cp == .v or right.cp == .t)) or
                ((left.cp == .lvt or left.cp == .t) and right.cp == .t) or
                right.cp == .extend or right.cp == .zwj or right.cp == .spacing_mark or left.cp == .prepend or
                (indic and linked and right.indic == .consonant) or
                (after_zwj and right.pictographic) or (odd_ri and right.cp == .regional_indicator);
        if (!joined) return boundary;
        after_zwj = pict and right.cp == .zwj;
        pict = right.pictographic or (pict and right.cp == .extend);
        switch (right.indic) {
            .consonant => {
                indic = true;
                linked = false;
            },
            .none => {
                indic = false;
                linked = false;
            },
            .extend => {},
            .linker => linked = true,
        }
        odd_ri = right.cp == .regional_indicator and !odd_ri;
        left = right;
    }
    return at;
}

/// An ASCII pair anchors a forward scan: the second byte begins a new cluster
/// unless the pair is CRLF. In normal source this skips almost all lookbehind.
fn restart(text: []const u8, at: usize) usize {
    var i = @min(at, text.len -| 1);
    while (i > 0) : (i -= 1) {
        if (text[i - 1] < 0x80 and text[i] < 0x80 and !(text[i - 1] == '\r' and text[i] == '\n')) break;
        if (text[i - 1] == '\n') break;
    }
    return i;
}

pub fn prev(text: []const u8, at: usize) usize {
    if (at == 0) return 0;
    var start = restart(text, at - 1);
    while (true) {
        const end = next(text, start);
        if (end >= at) return start;
        start = end;
    }
}

pub fn floor(text: []const u8, at: usize) usize {
    if (at == text.len) return at;
    const lo = prev(text, at);
    return if (next(text, lo) == at) at else lo;
}

pub fn ceil(text: []const u8, at: usize) usize {
    const lo = floor(text, at);
    return if (lo == at) at else next(text, lo);
}

test "extended clusters keep joined emoji, flags, marks, Hangul and Indic syllables together" {
    const clusters = [_][]const u8{ "A", "e\u{301}", "👨🏽‍👩‍👧‍👦", "🇨🇳", "🇺🇸", "\u{1100}\u{1161}\u{11a8}", "क्ष", "\r\n", "!" };
    const text = "Ae\u{301}👨🏽‍👩‍👧‍👦🇨🇳🇺🇸\u{1100}\u{1161}\u{11a8}क्ष\r\n!";
    var start: usize = 0;
    for (clusters) |cluster| {
        const end = start + cluster.len;
        try std.testing.expectEqual(end, next(text, start));
        try std.testing.expectEqual(start, prev(text, end));
        try std.testing.expectEqual(start, floor(text, start));
        for (start + 1..end) |at| {
            try std.testing.expectEqual(start, floor(text, at));
            try std.testing.expectEqual(end, ceil(text, at));
        }
        start = end;
    }
}
