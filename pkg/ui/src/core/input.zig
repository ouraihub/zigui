//! What the host tells a frame: where the pointer is, and what happened since the last frame.
//! Events (`pressed`, `released`, `keys`) are consumed by the first build of a frame; a
//! rebuild in the same frame sees none of them, so one click is never handled twice.
const std = @import("std");
const types = @import("types.zig");

pub const Key = enum {
    tab,
    enter,
    space,
    escape,
    backspace,
    delete,
    left,
    right,
    up,
    down,
    home,
    end,
    a,
    c,
    e,
    f,
    g,
    k,
    o,
    p,
    q,
    r,
    s,
    t,
    w,
    v,
    x,
    z,
    comma,
    f1,
    f10,
    insert,
    page_up,
    page_down,
    f2,
    f3,
    f4,
    f5,
    f6,
    f7,
    f8,
    f9,
    f11,
    f12,
    character,
};

pub const Mods = packed struct(u5) {
    shift: bool = false,
    ctrl: bool = false,
    alt: bool = false,
    super: bool = false,
    /// Windows Right Alt with the synthetic Control modifier used for text entry.
    alt_gr: bool = false,
};

pub const KeyEvent = struct {
    key: Key,
    mods: Mods = .{},
    /// Printable scalar for modified keys that do not have a named shortcut key.
    character: u21 = 0,
};

pub const max_keys = 16;
pub const max_text = 256;
pub const wheel_points_per_notch: f32 = 48;

pub const SecondaryButton = enum { middle, right };
pub const SecondaryButtons = packed struct(u2) {
    middle: bool = false,
    right: bool = false,
};

/// Marked text belongs to one focused field and persists until replaced or ended.
pub const Preedit = struct {
    owner: types.Id,
    text: []const u8,
    /// UTF-8 byte boundary within `text`.
    caret: usize,
};

pub const Input = struct {
    pointer: types.Point = .{ .x = -1, .y = -1 },
    pointer_mods: Mods = .{},
    secondary_down: SecondaryButtons = .{},
    secondary_pressed: ?SecondaryButton = null,
    secondary_released: ?SecondaryButton = null,
    /// The primary button is held now.
    pointer_down: bool = false,
    /// The primary button went down / up since the last frame.
    pressed: bool = false,
    released: bool = false,
    /// The native click-count signal belongs to this primary release only.
    double_click: bool = false,
    /// Control was held on the primary button's release event.
    ctrl_down: bool = false,
    /// Wheel movement since the last frame, logical points; positive y scrolls down.
    wheel: types.Point = .{},
    keys_buf: [max_keys]KeyEvent = undefined,
    keys_len: u8 = 0,
    /// Text typed since the last frame, UTF-8; the focused text field takes it.
    text_buf: [max_text]u8 = undefined,
    text_len: u16 = 0,
    /// The host borrows IME text to the frame; it may exceed the keyboard queue.
    ime_commit: ?[]const u8 = null,
    preedit: ?Preedit = null,

    pub fn text(in: *const Input) []const u8 {
        return in.ime_commit orelse in.text_buf[0..in.text_len];
    }

    /// Queues typed text. What does not fit in one frame is dropped at a character boundary,
    /// so a frame never sees half a character.
    pub fn pushText(in: *Input, str: []const u8) void {
        var n = @min(str.len, max_text - in.text_len);
        while (n > 0 and n < str.len and (str[n] & 0xc0) == 0x80) n -= 1;
        @memcpy(in.text_buf[in.text_len..][0..n], str[0..n]);
        in.text_len += @intCast(n);
    }

    pub fn keys(in: *const Input) []const KeyEvent {
        return in.keys_buf[0..in.keys_len];
    }

    /// Queues a key press; presses beyond `max_keys` in one frame are dropped, oldest kept.
    pub fn pushKey(in: *Input, e: KeyEvent) void {
        if (in.keys_len == max_keys) return;
        in.keys_buf[in.keys_len] = e;
        in.keys_len += 1;
    }

    pub fn hasEvents(in: *const Input) bool {
        return in.pressed or in.released or in.keys_len > 0 or in.text().len > 0 or
            in.secondary_pressed != null or in.secondary_released != null or
            in.wheel.x != 0 or in.wheel.y != 0;
    }

    pub fn clearEvents(in: *Input) void {
        in.pressed = false;
        in.released = false;
        in.double_click = false;
        in.ctrl_down = false;
        in.secondary_pressed = null;
        in.secondary_released = null;
        in.keys_len = 0;
        in.text_len = 0;
        in.ime_commit = null;
        in.wheel = .{};
    }

    /// Whether `key` was pressed this frame with exactly `mods`.
    pub fn keyPressed(in: *const Input, key: Key, mods: Mods) bool {
        for (in.keys()) |e| if (e.key == key and e.mods == mods) return true;
        return false;
    }
};

/// What a box's interaction was in this build, answered from the last laid-out tree.
pub const Interaction = struct {
    id: types.Id,
    hovered: bool,
    /// Pressed on this box and still held.
    pressed: bool,
    /// Pressed and released on this box, or activated from the keyboard while focused.
    clicked: bool,
    focused: bool,
};

test "keys beyond the frame's capacity are dropped" {
    var in: Input = .{};
    for (0..max_keys + 3) |_| in.pushKey(.{ .key = .tab });
    try std.testing.expectEqual(@as(usize, max_keys), in.keys().len);
    try std.testing.expect(in.keyPressed(.tab, .{}));
    try std.testing.expect(!in.keyPressed(.tab, .{ .shift = true }));
    in.clearEvents();
    try std.testing.expect(!in.hasEvents());
}

test "typed text that overflows a frame is cut at a character boundary" {
    var in: Input = .{};
    var long: [max_text - 1]u8 = undefined;
    @memset(&long, 'a');
    in.pushText(&long);
    in.pushText("中");
    try std.testing.expectEqual(@as(usize, max_text - 1), in.text().len);
}
