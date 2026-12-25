//! Borrowed, bounded client-coordinate file drops from Windows Explorer.
const std = @import("std");
const w = @import("win32.zig");
const types = @import("../../../core/types.zig");

pub const message = 0x0233; // WM_DROPFILES
pub const Callback = *const fn (*anyopaque, types.Point, []const []const u8) void;
extern "shell32" fn DragAcceptFiles(w.HWND, w.BOOL) callconv(.winapi) void;
extern "shell32" fn DragFinish(usize) callconv(.winapi) void;
extern "shell32" fn DragQueryPoint(usize, *w.POINT) callconv(.winapi) w.BOOL;
extern "shell32" fn DragQueryFileW(usize, u32, ?[*]u16, u32) callconv(.winapi) u32;

pub fn enable(hwnd: w.HWND) void {
    DragAcceptFiles(hwnd, 1);
}

pub fn receive(gpa: std.mem.Allocator, handle: usize, scale: f32, ptr: ?*anyopaque, cb: ?Callback) void {
    defer DragFinish(handle);
    const callback = cb orelse return;
    var point: w.POINT = undefined;
    if (DragQueryPoint(handle, &point) == 0) return;
    const count = DragQueryFileW(handle, 0xffffffff, null, 0);
    var paths: [16][]const u8 = undefined;
    if (count == 0 or count > paths.len) return;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var wide: [4097]u16 = undefined;
    for (paths[0..count], 0..) |*path, i| {
        const index: u32 = @intCast(i);
        const len = DragQueryFileW(handle, index, null, 0);
        if (len == 0 or len >= wide.len or DragQueryFileW(handle, index, &wide, wide.len) != len) return;
        path.* = std.unicode.utf16LeToUtf8Alloc(arena.allocator(), wide[0..len]) catch return;
    }
    callback(ptr.?, .{ .x = @as(f32, @floatFromInt(point.x)) / scale, .y = @as(f32, @floatFromInt(point.y)) / scale }, paths[0..count]);
}
