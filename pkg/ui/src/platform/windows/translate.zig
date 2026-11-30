//! Win32 messages as zigui input: pointer in logical points, wheel in points (120 units, one
//! notch, is three lines of 16 points), keys by virtual key, typed text as UTF-8 with UTF-16
//! surrogate pairs joined. Pure: the window feeds it messages, tests feed it numbers.
const std = @import("std");
const w = @import("win32.zig");
const input = @import("../../input.zig");
const types = @import("../../types.zig");

pub const points_per_notch: f32 = 48;

pub const Translator = struct {
    /// Physical pixels per logical point.
    scale: f32 = 1,
    /// The high surrogate of a pair whose low half has not come yet.
    pending_high: ?u16 = null,

    /// Updates `in` for `msg`; true when it was an input message the frame should see.
    pub fn apply(
        t: *Translator,
        in: *input.Input,
        msg: u32,
        wp: w.WPARAM,
        lp: w.LPARAM,
        mods: input.Mods,
    ) bool {
        switch (msg) {
            w.WM_MOUSEMOVE => in.pointer = t.toPoints(w.pointOf(lp)),
            w.WM_LBUTTONDOWN => {
                in.pointer = t.toPoints(w.pointOf(lp));
                in.pointer_down = true;
                in.pressed = true;
            },
            w.WM_LBUTTONUP => {
                in.pointer = t.toPoints(w.pointOf(lp));
                in.pointer_down = false;
                in.released = true;
                in.ctrl_down = mods.ctrl;
            },
            w.WM_MOUSELEAVE => in.pointer = .{ .x = -1, .y = -1 },
            w.WM_CAPTURECHANGED => if (in.pointer_down) {
                // Capture taken away mid-press (a dialog, Alt+Tab): no click comes of it.
                in.pointer_down = false;
            },
            w.WM_MOUSEWHEEL, w.WM_MOUSEHWHEEL => {
                const delta: f32 = @floatFromInt(@as(i16, @bitCast(w.hiword(wp))));
                const pts = delta / 120 * points_per_notch;
                // Wheel up (positive delta) scrolls content up; right tilt scrolls right.
                if (msg == w.WM_MOUSEWHEEL) in.wheel.y -= pts else in.wheel.x += pts;
            },
            w.WM_KEYDOWN, w.WM_SYSKEYDOWN => {
                const vk: u8 = @truncate(wp);
                const k = keyOf(vk) orelse if (mods.ctrl and !mods.alt) switch (vk) {
                    'A' => input.Key.a,
                    'C' => input.Key.c,
                    'E' => input.Key.e,
                    'F' => .f,
                    'G' => .g,
                    'K' => .k,
                    'O' => .o,
                    'P' => .p,
                    'Q' => .q,
                    'R' => .r,
                    'S' => .s,
                    'T' => .t,
                    'W' => .w,
                    0xBC => .comma,
                    'V' => input.Key.v,
                    'X' => input.Key.x,
                    'Z' => input.Key.z,
                    'B', 'D', 'H'...'J', 'L'...'N', 'U', 'Y' => .character,
                    else => return false,
                } else if (mods.alt and !mods.ctrl and vk >= 'A' and vk <= 'Z')
                    input.Key.character
                else
                    return false;
                in.pushKey(.{
                    .key = k,
                    .mods = mods,
                    .character = if (k != .character) 0 else if (mods.shift) vk else std.ascii.toLower(vk),
                });
            },
            w.WM_CHAR => return t.char(in, @truncate(wp)),
            else => return false,
        }
        return true;
    }

    fn toPoints(t: *const Translator, p: w.POINT) types.Point {
        return .{
            .x = @as(f32, @floatFromInt(p.x)) / t.scale,
            .y = @as(f32, @floatFromInt(p.y)) / t.scale,
        };
    }

    fn char(t: *Translator, in: *input.Input, unit: u16) bool {
        if (unit >= 0xD800 and unit <= 0xDBFF) {
            t.pending_high = unit;
            return false;
        }
        var cp: u21 = unit;
        if (unit >= 0xDC00 and unit <= 0xDFFF) {
            const high = t.pending_high orelse return false; // a lone low half: dropped
            cp = 0x10000 + ((@as(u21, high) - 0xD800) << 10) + (unit - 0xDC00);
        }
        t.pending_high = null;
        // Control characters arrive as keys (Enter, Tab, Backspace), not text.
        if (cp < 0x20 or cp == 0x7F) return false;
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &buf) catch return false;
        in.pushText(buf[0..n]);
        return true;
    }
};

pub fn keyOf(vk: u8) ?input.Key {
    return switch (vk) {
        0x09 => .tab,
        0x0D => .enter,
        0x20 => .space,
        0x1B => .escape,
        0x08 => .backspace,
        0x2E => .delete,
        0x25 => .left,
        0x27 => .right,
        0x26 => .up,
        0x28 => .down,
        0x24 => .home,
        0x23 => .end,
        0x2D => .insert,
        0x21 => .page_up,
        0x22 => .page_down,
        0x70 => .f1,
        0x71 => .f2,
        0x72 => .f3,
        0x73 => .f4,
        0x74 => .f5,
        0x75 => .f6,
        0x76 => .f7,
        0x77 => .f8,
        0x78 => .f9,
        0x79 => .f10,
        0x7A => .f11,
        0x7B => .f12,
        else => null,
    };
}

const testing = std.testing;

fn lparamOf(x: i16, y: i16) w.LPARAM {
    const lo: u16 = @bitCast(x);
    const hi: u16 = @bitCast(y);
    return @bitCast(@as(usize, lo) | @as(usize, hi) << 16);
}

test "pointer positions become logical points at the window's scale" {
    var t: Translator = .{ .scale = 1.5 };
    var in: input.Input = .{};
    _ = t.apply(&in, w.WM_LBUTTONDOWN, 0, lparamOf(150, 30), .{});
    try testing.expectEqual(types.Point{ .x = 100, .y = 20 }, in.pointer);
    try testing.expect(in.pressed and in.pointer_down);
    _ = t.apply(&in, w.WM_LBUTTONUP, 0, lparamOf(-3, 3), .{});
    try testing.expectEqual(types.Point{ .x = -2, .y = 2 }, in.pointer);
    try testing.expect(in.released and !in.pointer_down);
}

test "a wheel notch up scrolls up by three lines; deltas add up within a frame" {
    var t: Translator = .{};
    var in: input.Input = .{};
    const up: usize = @as(usize, @as(u16, @bitCast(@as(i16, 120)))) << 16;
    _ = t.apply(&in, w.WM_MOUSEWHEEL, up, 0, .{});
    _ = t.apply(&in, w.WM_MOUSEWHEEL, up, 0, .{});
    try testing.expectEqual(@as(f32, -96), in.wheel.y);
}

test "surrogate pairs join into one UTF-8 character; control characters are not text" {
    var t: Translator = .{};
    var in: input.Input = .{};
    _ = t.apply(&in, w.WM_CHAR, 'a', 0, .{});
    _ = t.apply(&in, w.WM_CHAR, 0x4E2D, 0, .{});
    try testing.expect(!t.apply(&in, w.WM_CHAR, 0xD83D, 0, .{}));
    _ = t.apply(&in, w.WM_CHAR, 0xDE00, 0, .{});
    _ = t.apply(&in, w.WM_CHAR, 0x0D, 0, .{});
    try testing.expectEqualStrings("a中😀", in.text());
}

test "keys map by virtual key with their modifiers" {
    var t: Translator = .{};
    var in: input.Input = .{};
    try testing.expect(t.apply(&in, w.WM_KEYDOWN, 0x09, 0, .{ .shift = true }));
    try testing.expect(!t.apply(&in, w.WM_KEYDOWN, 0x41, 0, .{}));
    try testing.expect(in.keyPressed(.tab, .{ .shift = true }));
    const shortcut: input.Mods = .{ .ctrl = true, .shift = true };
    try testing.expect(!t.apply(&in, w.WM_KEYDOWN, 'E', 0, .{}));
    try testing.expect(t.apply(&in, w.WM_KEYDOWN, 'E', 0, shortcut));
    try testing.expect(in.keyPressed(.e, shortcut));
    try testing.expect(!t.apply(&in, w.WM_KEYDOWN, 'O', 0, .{}));
    try testing.expect(t.apply(&in, w.WM_KEYDOWN, 'O', 0, .{ .ctrl = true }));
    try testing.expect(in.keyPressed(.o, .{ .ctrl = true }));
    try testing.expect(t.apply(&in, w.WM_KEYDOWN, 0x79, 0, .{}));
    try testing.expect(in.keyPressed(.f10, .{}));
    try testing.expect(t.apply(&in, w.WM_KEYDOWN, 0x70, 0, .{}));
    try testing.expect(in.keyPressed(.f1, .{}));
    for ([_]u8{ 'F', 'G', 'P', 'R' }, [_]input.Key{ .f, .g, .p, .r }) |vk, key| {
        try testing.expect(t.apply(&in, w.WM_KEYDOWN, vk, 0, shortcut));
        try testing.expect(in.keyPressed(key, shortcut));
    }
}

test "losing capture mid-press releases without a click" {
    var t: Translator = .{};
    var in: input.Input = .{};
    _ = t.apply(&in, w.WM_LBUTTONDOWN, 0, lparamOf(1, 1), .{});
    in.clearEvents();
    _ = t.apply(&in, w.WM_CAPTURECHANGED, 0, 0, .{});
    try testing.expect(!in.pointer_down and !in.released);
}
