//! Portable notation for the Windows workbench's one- and two-stroke shortcuts.
const std = @import("std");
const input = @import("zigui_ui").input;
const Event = input.KeyEvent;
const Shortcut = @This();

strokes: [2]Event = @splat(.{ .key = .character }),
len: u8 = 0,

/// Rejects text-entry keys and navigation keys reserved by the window when unmodified.
pub fn parse(text: []const u8) ?Shortcut {
    if (text.len > 128) return null;
    var words = std.mem.tokenizeAny(u8, text, " \t\r\n");
    var result: Shortcut = .{};
    while (words.next()) |word| {
        if (result.len == result.strokes.len) return null;
        result.strokes[result.len] = stroke(word) orelse return null;
        result.len += 1;
    }
    return if (result.len == 0) null else result;
}

fn stroke(word: []const u8) ?Event {
    var lower: [128]u8 = undefined;
    var rest: []const u8 = std.ascii.lowerString(lower[0..word.len], word);
    var mods: input.Mods = .{};
    // Consume "name-" / "name+" modifier prefixes; what remains is the key, which may itself be
    // '-', '=' or '+' as in Rust's "ctrl--", "ctrl-=" and "ctrl-+".
    while (modifier(rest)) |m| {
        switch (m.mod) {
            .ctrl => if (mods.ctrl) return null else {
                mods.ctrl = true;
            },
            .shift => if (mods.shift) return null else {
                mods.shift = true;
            },
            .alt => if (mods.alt) return null else {
                mods.alt = true;
            },
        }
        rest = rest[m.len..];
    }
    if (rest.len == 0) return null;
    const modified = mods.ctrl or mods.alt;
    if (rest.len == 1 and (std.ascii.isAlphanumeric(rest[0]) or std.mem.indexOfScalar(u8, "=-+", rest[0]) != null)) {
        if (!modified) return null;
        return .{ .key = .character, .character = rest[0], .mods = mods };
    }
    const key = if (std.mem.eql(u8, rest, ",")) .comma else std.meta.stringToEnum(input.Key, rest) orelse return null;
    switch (key) {
        .f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f11, .f12 => {},
        .tab, .escape, .f10, .character => return null,
        else => if (!modified) return null,
    }
    if (mods.alt and !mods.ctrl and (key == .f4 or key == .space)) return null;
    if (key == .comma and (!mods.ctrl or mods.alt)) return null;
    return .{ .key = key, .mods = mods };
}

/// A leading modifier name followed by '-' or '+', with at least one byte after it.
fn modifier(text: []const u8) ?struct { mod: enum { ctrl, shift, alt }, len: usize } {
    inline for (.{ .{ "ctrl", .ctrl }, .{ "shift", .shift }, .{ "alt", .alt } }) |pair| {
        const name = pair[0];
        if (text.len > name.len + 1 and std.mem.startsWith(u8, text, name) and (text[name.len] == '-' or text[name.len] == '+'))
            return .{ .mod = pair[1], .len = name.len + 1 };
    }
    return null;
}

fn character(e: Event) u21 {
    if (e.key == .character) {
        return if (e.character <= 127) std.ascii.toLower(@intCast(e.character)) else e.character;
    }
    const name = @tagName(e.key);
    return if (name.len == 1) name[0] else 0;
}

/// Named letter keydown and character events match the same canonical key.
pub fn matches(a: Event, b: Event) bool {
    if (a.mods != b.mods or a.mods.alt_gr) return false;
    const ca = character(a);
    const cb = character(b);
    if (ca != 0 or cb != 0) return ca == cb;
    return a.key == b.key;
}

/// Writes the canonical spelling into caller-owned storage.
pub fn format(self: Shortcut, buf: *[128]u8) []const u8 {
    var writer: std.Io.Writer = .fixed(buf);
    for (self.strokes[0..self.len], 0..) |e, i| {
        if (i != 0) writer.writeByte(' ') catch unreachable;
        if (e.mods.ctrl) writer.writeAll("ctrl-") catch unreachable;
        if (e.mods.alt) writer.writeAll("alt-") catch unreachable;
        if (e.mods.shift) writer.writeAll("shift-") catch unreachable;
        const ch = character(e);
        if (ch != 0) writer.writeByte(@intCast(ch)) catch unreachable else writer.writeAll(if (e.key == .comma) "," else @tagName(e.key)) catch unreachable;
    }
    return writer.buffered();
}

test "shortcut notation normalizes modifier order and matches Windows letter keydown" {
    const parsed = parse("CTRL+Shift+P  alt-x").?;
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("ctrl-shift-p alt-x", parsed.format(&buf));
    try std.testing.expect(matches(parsed.strokes[0], .{ .key = .p, .mods = .{ .ctrl = true, .shift = true } }));
    for ([_][]const u8{ "a", "ctrl-ctrl-p", "alt-f4", "ctrl-tab", "f10", "f1 f2 f3", "ctrl-", "=", "ctrl-shift" }) |text| {
        try std.testing.expect(parse(text) == null);
    }
}

test "zoom shortcuts parse symbol keys after a dash separator" {
    var buf: [128]u8 = undefined;
    for ([_][2][]const u8{ .{ "ctrl-=", "ctrl-=" }, .{ "ctrl--", "ctrl--" }, .{ "ctrl-0", "ctrl-0" }, .{ "ctrl-+", "ctrl-+" }, .{ "ctrl+shift+=", "ctrl-shift-=" } }) |case| {
        try std.testing.expectEqualStrings(case[1], parse(case[0]).?.format(&buf));
    }
    try std.testing.expect(matches(parse("ctrl--").?.strokes[0], .{ .key = .character, .character = '-', .mods = .{ .ctrl = true } }));
    try std.testing.expect(!matches(parse("ctrl-=").?.strokes[0], .{ .key = .character, .character = '-', .mods = .{ .ctrl = true } }));
}
