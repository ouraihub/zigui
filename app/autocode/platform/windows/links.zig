//! Opens a host-approved URL in the system's default browser.
const std = @import("std");

extern "shell32" fn ShellExecuteW(?*anyopaque, ?[*:0]const u16, [*:0]const u16, ?[*:0]const u16, ?[*:0]const u16, i32) callconv(.winapi) usize;

pub fn open(a: std.mem.Allocator, url: []const u8) error{ OutOfMemory, InvalidUtf8, OpenKeySiteFailed }!void {
    const wide = try std.unicode.utf8ToUtf16LeAllocZ(a, url);
    defer a.free(wide);
    if (ShellExecuteW(null, null, wide, null, null, 1) <= 32) return error.OpenKeySiteFailed;
}
