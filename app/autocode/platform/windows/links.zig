//! Opens host-approved URLs and the user settings file through Windows.
const std = @import("std");

extern "shell32" fn ShellExecuteW(?*anyopaque, ?[*:0]const u16, [*:0]const u16, ?[*:0]const u16, ?[*:0]const u16, i32) callconv(.winapi) usize;

pub fn open(a: std.mem.Allocator, url: []const u8) error{ OutOfMemory, InvalidUtf8, OpenKeySiteFailed }!void {
    const wide = try std.unicode.utf8ToUtf16LeAllocZ(a, url);
    defer a.free(wide);
    if (ShellExecuteW(null, null, wide, null, null, 1) <= 32) return error.OpenKeySiteFailed;
}

/// Opens the host's own settings file in Notepad; no file association is required.
pub fn editSettings(a: std.mem.Allocator, path: []const u8) !void {
    const suffix = std.unicode.utf8ToUtf16LeStringLiteral("\\notepad.exe");
    var program: [260]u16 = undefined;
    const n = GetSystemDirectoryW(&program, program.len);
    if (n == 0 or n >= program.len - suffix.len) return error.SystemEditorNotFound;
    @memcpy(program[n..][0 .. suffix.len + 1], suffix[0 .. suffix.len + 1]);
    const quoted = try std.fmt.allocPrint(a, "\"{s}\"", .{path});
    defer a.free(quoted);
    const wide = try std.unicode.wtf8ToWtf16LeAllocZ(a, quoted);
    defer a.free(wide);
    if (ShellExecuteW(null, null, @ptrCast(&program), wide, null, 1) <= 32)
        return error.OpenSettingsEditorFailed;
}

extern "kernel32" fn GetSystemDirectoryW([*]u16, u32) callconv(.winapi) u32;
