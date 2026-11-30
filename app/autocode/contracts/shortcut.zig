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
    const token = std.ascii.lowerString(lower[0..word.len], word);
    var parts = std.mem.splitAny(u8, token, "-+");
    var mods: input.Mods = .{};
    while (parts.next()) |part| {
        const more = parts.peek() != null;
        if (!more) {
            const modified = mods.ctrl or mods.alt;
            if (part.len == 1 and std.ascii.isAlphanumeric(part[0])) {
                if (!modified) return null;
                return .{ .key = .character, .character = part[0], .mods = mods };
            }
            const key = if (std.mem.eql(u8, part, ",")) .comma else std.meta.stringToEnum(input.Key, part) orelse return null;
            switch (key) {
                .f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f11, .f12 => {},
                .tab, .escape, .f10, .character => return null,
                else => if (!modified) return null,
            }
            if (mods.alt and !mods.ctrl and (key == .f4 or key == .space)) return null;
            if (key == .comma and (!mods.ctrl or mods.alt)) return null;
            return .{ .key = key, .mods = mods };
        }
        if (std.mem.eql(u8, part, "ctrl") and !mods.ctrl) {
            mods.ctrl = true;
        } else if (std.mem.eql(u8, part, "shift") and !mods.shift) {
            mods.shift = true;
        } else if (std.mem.eql(u8, part, "alt") and !mods.alt) {
            mods.alt = true;
        } else return null;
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
    for ([_][]const u8{ "a", "ctrl-ctrl-p", "alt-f4", "ctrl-tab", "f10", "f1 f2 f3" }) |text| {
        try std.testing.expect(parse(text) == null);
    }
}
