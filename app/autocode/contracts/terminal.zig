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
    shape: enum { block, underline, bar } = .block,
};

pub const Screen = struct {
    size: Size = .{},
    cells: []const Cell = &.{},
    cursor: ?Cursor = null,
    scrolled: bool = false,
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

pub const Input = union(enum) {
    text: []const u8,
    paste: []const u8,
    key: struct { value: Key, mods: Mods },
    character: struct { value: u21, mods: Mods },
};
