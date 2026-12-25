//! What a frame asks of the window around it, beyond its pixels: the pointer's shape, the
//! parts of a frameless window that act as its title bar, a window action, another frame on
//! the next vblank, and the clipboard. The view declares these; the platform carries them out
//! after the frame. Tester keeps them for assertions and a clipboard in memory.
const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");

pub const Cursor = enum { arrow, hand, text, resize_ew, resize_ns };

/// A part of a frameless window's own title bar. `caption` drags the window (and snaps and
/// maximizes on double click, as the system's does); buttons are ordinary widgets that
/// request an `Action`.
pub const Region = enum { caption };

pub const RegionRect = struct {
    rect: types.Rect,
    kind: Region,
};

pub const Action = enum { minimize, toggle_maximize, close };

/// Text on the system clipboard. `read` returns frame memory from `arena`, or null when the
/// clipboard holds no text or cannot be opened (another program has it); `write` reports
/// whether the text was placed. Line breaks are `\n` on this side of the interface.
pub const Clipboard = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        read: *const fn (*anyopaque, Allocator) ?[]const u8,
        write: *const fn (*anyopaque, []const u8) bool,
    };

    pub fn read(c: Clipboard, arena: Allocator) ?[]const u8 {
        return c.vtable.read(c.ptr, arena);
    }

    pub fn write(c: Clipboard, str: []const u8) bool {
        return c.vtable.write(c.ptr, str);
    }
};

/// A clipboard in memory, for tests and for windows that must not touch the system's.
pub const MemoryClipboard = struct {
    gpa: Allocator,
    text: ?[]u8 = null,

    pub fn deinit(m: *MemoryClipboard) void {
        if (m.text) |t| m.gpa.free(t);
        m.* = undefined;
    }

    pub fn clipboard(m: *MemoryClipboard) Clipboard {
        return .{ .ptr = m, .vtable = &.{ .read = read, .write = write } };
    }

    fn read(p: *anyopaque, arena: Allocator) ?[]const u8 {
        const m: *MemoryClipboard = @ptrCast(@alignCast(p));
        const t = m.text orelse return null;
        return arena.dupe(u8, t) catch null;
    }

    fn write(p: *anyopaque, str: []const u8) bool {
        const m: *MemoryClipboard = @ptrCast(@alignCast(p));
        const copy = m.gpa.dupe(u8, str) catch return false;
        if (m.text) |t| m.gpa.free(t);
        m.text = copy;
        return true;
    }
};

test "the memory clipboard keeps the last text written" {
    var m: MemoryClipboard = .{ .gpa = std.testing.allocator };
    defer m.deinit();
    const c = m.clipboard();
    try std.testing.expect(c.read(std.testing.allocator) == null);
    try std.testing.expect(c.write("一"));
    try std.testing.expect(c.write("二"));
    const got = c.read(std.testing.allocator).?;
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("二", got);
}
