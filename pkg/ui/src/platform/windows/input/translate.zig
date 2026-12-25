//! Win32 messages as zigui input: pointer in logical points, wheel in points (120 units, one
//! notch, is three lines of 16 points), keys by virtual key, typed text as UTF-8 with UTF-16
//! surrogate pairs joined. Pure: the window feeds it messages, tests feed it numbers.
const std = @import("std");
const w = @import("../system/win32.zig");
const input = @import("../../../core/input.zig");
const types = @import("../../../core/types.zig");

pub const Translator = struct {
    /// Physical pixels per logical point.
    scale: f32 = 1,
    /// The high surrogate of a pair whose low half has not come yet.
    pending_high: ?u16 = null,
    /// Workbench shortcuts use keydown; terminal Meta continues to use translated text.
    alt_keydown: bool = false,
    double_press: bool = false,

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
            w.WM_MOUSEMOVE,
            w.WM_LBUTTONDOWN,
            w.WM_LBUTTONDBLCLK,
            w.WM_LBUTTONUP,
            w.WM_RBUTTONDOWN,
            w.WM_RBUTTONUP,
            w.WM_MBUTTONDOWN,
            w.WM_MBUTTONUP,
            => {
                in.pointer = t.toPoints(w.pointOf(lp));
                in.pointer_mods = mods;
                switch (msg) {
                    w.WM_LBUTTONDOWN, w.WM_LBUTTONDBLCLK => {
                        t.double_press = msg == w.WM_LBUTTONDBLCLK;
                        in.pointer_down = true;
                        in.pressed = true;
                    },
                    w.WM_LBUTTONUP => {
                        in.pointer_down = false;
                        in.released = true;
                        in.double_click = t.double_press;
                        t.double_press = false;
                        in.ctrl_down = mods.ctrl and !mods.alt_gr;
                    },
                    w.WM_RBUTTONDOWN, w.WM_MBUTTONDOWN => {
                        const button: input.SecondaryButton = if (msg == w.WM_RBUTTONDOWN) .right else .middle;
                        if (button == .right) in.secondary_down.right = true else in.secondary_down.middle = true;
                        in.secondary_pressed = button;
                    },
                    w.WM_RBUTTONUP, w.WM_MBUTTONUP => {
                        const button: input.SecondaryButton = if (msg == w.WM_RBUTTONUP) .right else .middle;
                        if (button == .right) in.secondary_down.right = false else in.secondary_down.middle = false;
                        in.secondary_released = button;
                    },
                    else => {},
                }
            },
            w.WM_MOUSELEAVE => in.pointer = .{ .x = -1, .y = -1 },
            w.WM_CAPTURECHANGED => {
                // Capture taken away mid-press (a dialog, Alt+Tab): no click comes of it.
                in.pointer_down = false;
                t.double_press = false;
                in.secondary_down = .{};
            },
            w.WM_MOUSEWHEEL, w.WM_MOUSEHWHEEL => {
                in.pointer_mods = mods;
                const delta: f32 = @floatFromInt(@as(i16, @bitCast(w.hiword(wp))));
                const pts = delta / 120 * input.wheel_points_per_notch;
                // Wheel up (positive delta) scrolls content up; right tilt scrolls right.
                if (msg == w.WM_MOUSEWHEEL) in.wheel.y -= pts else in.wheel.x += pts;
            },
            w.WM_KEYDOWN, w.WM_SYSKEYDOWN => {
                const vk: u8 = @truncate(wp);
                // Let TranslateMessage deliver the composed character, including AltGr+Space.
                if (mods.alt_gr and (vk == 0x20 or keyOf(vk) == null)) return false;
                // Alt+Space and Alt+F4 belong to the Windows system menu/window.
                if (mods.alt and !mods.ctrl and (vk == 0x20 or vk == 0x73)) return false;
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
                    'B', 'D', 'H'...'J', 'L'...'N', 'U', 'Y', '0'...'9', 0xBB, 0xBD => .character,
                    else => return false,
                } else if (!mods.alt_gr and (mods.ctrl or (mods.alt and t.alt_keydown)) and
                    std.ascii.isAlphanumeric(vk))
                    input.Key.character
                else
                    return false;
                in.pushKey(.{
                    .key = k,
                    .mods = mods,
                    // VK_OEM_PLUS / VK_OEM_MINUS report the unshifted key, so Ctrl+Shift+= stays
                    // distinguishable as shift-= (Rust's "ctrl-shift-=" binding).
                    .character = if (k != .character) 0 else switch (vk) {
                        0xBB => '=',
                        0xBD => '-',
                        else => if (mods.shift) vk else std.ascii.toLower(vk),
                    },
                });
            },
            w.WM_CHAR, w.WM_SYSCHAR => {
                if (msg == w.WM_SYSCHAR and !mods.alt_gr) {
                    if (!mods.alt or mods.ctrl or mods.super or wp == ' ') return false;
                    const cp = t.scalar(@truncate(wp)) orelse return true;
                    in.pushKey(.{ .key = .character, .character = cp, .mods = mods });
                    return true;
                }
                const cp = t.scalar(@truncate(wp)) orelse return false;
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(cp, &buf) catch return false;
                in.pushText(buf[0..n]);
            },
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

    fn scalar(t: *Translator, unit: u16) ?u21 {
        if (unit >= 0xD800 and unit <= 0xDBFF) {
            t.pending_high = unit;
            return null;
        }
        var cp: u21 = unit;
        if (unit >= 0xDC00 and unit <= 0xDFFF) {
            const high = t.pending_high orelse return null; // a lone low half: dropped
            cp = 0x10000 + ((@as(u21, high) - 0xD800) << 10) + (unit - 0xDC00);
        }
        t.pending_high = null;
        // Control characters arrive as keys (Enter, Tab, Backspace), not text.
        return if (cp < 0x20 or cp == 0x7F) null else cp;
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

test "Meta uses translated text without swallowing AltGr or the Windows system menu" {
    var translator: Translator = .{};
    var in: input.Input = .{};
    const alt: input.Mods = .{ .alt = true };
    const alt_gr: input.Mods = .{ .alt = true, .ctrl = true, .alt_gr = true };
    try testing.expect(!translator.apply(&in, w.WM_SYSKEYDOWN, '7', 0, alt));
    try testing.expect(translator.apply(&in, w.WM_SYSCHAR, '7', 0, alt));
    try testing.expectEqual(@as(usize, 1), in.keys().len);
    try testing.expectEqual(@as(u21, '7'), in.keys()[0].character);
    try testing.expect(!translator.apply(&in, w.WM_SYSKEYDOWN, ' ', 0, alt));
    try testing.expect(!translator.apply(&in, w.WM_SYSCHAR, ' ', 0, alt));
    in.clearEvents();
    try testing.expect(!translator.apply(&in, w.WM_KEYDOWN, 'E', 0, alt_gr));
    try testing.expect(translator.apply(&in, w.WM_CHAR, 0x20ac, 0, alt_gr));
    try testing.expectEqualStrings("€", in.text());
    try testing.expectEqual(@as(usize, 0), in.keys().len);
    try testing.expect(translator.apply(&in, w.WM_KEYDOWN, 'E', 0, .{ .ctrl = true, .alt = true }));
    try testing.expectEqual(@as(u21, 'e'), in.keys()[0].character);
}

test "modified alphanumeric shortcut keys use keydown without changing terminal Meta" {
    var translator: Translator = .{ .alt_keydown = true };
    var in: input.Input = .{};
    try testing.expect(translator.apply(&in, w.WM_SYSKEYDOWN, 'X', 0, .{ .alt = true }));
    try testing.expect(translator.apply(&in, w.WM_KEYDOWN, '1', 0, .{ .ctrl = true }));
    try testing.expectEqual(@as(u21, 'x'), in.keys()[0].character);
    try testing.expectEqual(@as(u21, '1'), in.keys()[1].character);
    try testing.expect(!translator.apply(&in, w.WM_KEYDOWN, '1', 0, .{}));
    in.clearEvents();
    try testing.expect(translator.apply(&in, w.WM_KEYDOWN, 0xBB, 0, .{ .ctrl = true }));
    try testing.expect(translator.apply(&in, w.WM_KEYDOWN, 0xBD, 0, .{ .ctrl = true }));
    try testing.expect(translator.apply(&in, w.WM_KEYDOWN, 0xBB, 0, .{ .ctrl = true, .shift = true }));
    try testing.expectEqual(@as(u21, '='), in.keys()[0].character);
    try testing.expectEqual(@as(u21, '-'), in.keys()[1].character);
    try testing.expect(in.keys()[2].character == '=' and in.keys()[2].mods.shift);
    try testing.expect(!translator.apply(&in, w.WM_KEYDOWN, 0xBB, 0, .{}));
}

test "right and middle buttons do not synthesize primary clicks" {
    var translator: Translator = .{};
    var in: input.Input = .{};
    const mods: input.Mods = .{ .shift = true, .ctrl = true };
    try testing.expect(translator.apply(&in, w.WM_RBUTTONDOWN, 0, lparamOf(3, 4), mods));
    try testing.expect(in.secondary_down.right and !in.pressed);
    try testing.expectEqual(input.SecondaryButton.right, in.secondary_pressed.?);
    try testing.expectEqual(mods, in.pointer_mods);
    in.clearEvents();
    try testing.expect(in.secondary_down.right and in.secondary_pressed == null);
    try testing.expect(translator.apply(&in, w.WM_MBUTTONDOWN, 0, lparamOf(3, 4), .{}));
    try testing.expect(translator.apply(&in, w.WM_RBUTTONUP, 0, lparamOf(5, 4), .{}));
    try testing.expect(in.secondary_down.middle and !in.secondary_down.right and !in.released);
    try testing.expectEqual(input.SecondaryButton.right, in.secondary_released.?);
}

test "double click follows the captured second release" {
    var translator: Translator = .{};
    var in: input.Input = .{};
    const p = lparamOf(3, 4);
    try testing.expect(translator.apply(&in, w.WM_LBUTTONDBLCLK, 0, p, .{}));
    try testing.expect(in.pressed and !in.double_click);
    in.clearEvents();
    try testing.expect(translator.apply(&in, w.WM_LBUTTONUP, 0, p, .{}));
    try testing.expect(in.released and in.double_click);
    in.clearEvents();
    try testing.expect(!in.double_click);
}
