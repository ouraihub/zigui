//! Terminal screen and input values shared by the view and ConPTY host.
pub const max_cols = 320;
pub const max_rows = 100;
pub const max_cells = max_cols * max_rows;

pub const Size = struct {
    cols: u16 = 120,
    rows: u16 = 24,
};

pub const Color = enum(u32) {
    default_foreground = 0x1000000,
    default_background = 0x1000001,
    _,

    /// Default colors and basic ANSI colors may be contrast-adjusted. Raw RGB
    /// and the decoded extended xterm palette are exact application colors.
    pub fn isExact(value: Color) bool {
        return @backingInt(value) <= 0xffffff;
    }
};

pub const Cell = struct {
    chars: [6]u21 = @splat(0),
    width: u2 = 1,
    fg: Color = .default_foreground,
    bg: Color = .default_background,
    bold: bool = false,
    underline: bool = false,
    reverse: bool = false,
    strike: bool = false,
    conceal: bool = false,
};

pub const Cursor = struct {
    row: u16 = 0,
    col: u16 = 0,
    shape: enum { block, underline, bar, hollow } = .block,
    blink: bool = false,
};

pub const Title = struct {
    pub const capacity = 512;
    bytes: [capacity]u8 = @splat(0),
    len: u16 = 0,

    pub fn slice(self: *const Title) []const u8 {
        return self.bytes[0..self.len];
    }
};

pub const Screen = struct {
    size: Size = .{},
    cells: []const Cell = &.{},
    cursor: ?Cursor = null,
    scrolled: bool = false,
    history_len: u32 = 0,
    scroll_offset: u32 = 0,
    alternate: bool = false,
    mouse_reporting: bool = false,
    title: Title = .{},
    bell_count: u64 = 0,
};

pub const Key = enum {
    enter,
    tab,
    backspace,
    escape,
    insert,
    delete,
    home,
    end,
    page_up,
    page_down,
    up,
    down,
    left,
    right,
    f1,
    f2,
    f3,
    f4,
    f5,
    f6,
    f7,
    f8,
    f9,
    f10,
    f11,
    f12,
};

pub const Mods = packed struct(u3) { shift: bool = false, alt: bool = false, ctrl: bool = false };

pub const Mouse = struct {
    pub const Button = enum { left, middle, right };
    pub const Action = union(enum) {
        move,
        press: Button,
        release: Button,
        /// Whole steps; positive x is right and positive y is up.
        wheel: struct { x: i32 = 0, y: i32 = 0 },
    };

    /// Zero-based grid coordinates. Events outside the live grid are ignored.
    row: u16,
    col: u16,
    mods: Mods = .{},
    action: Action,
};

pub const Input = union(enum) {
    text: []const u8,
    paste: []const u8,
    key: struct { value: Key, mods: Mods },
    character: struct { value: u21, mods: Mods },
    mouse: Mouse,
};

pub fn isControl(cp: u21) bool {
    return cp <= 0x1f or (cp >= 0x7f and cp <= 0x9f) or
        cp == 0x061c or cp == 0x200e or cp == 0x200f or
        (cp >= 0x2028 and cp <= 0x202e) or (cp >= 0x2066 and cp <= 0x2069);
}
