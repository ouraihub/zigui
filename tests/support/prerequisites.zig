//! Test-only environment requirements. Never report paths, user values or external output.
const std = @import("std");
const builtin = @import("builtin");
/// Strict runs compare existing baselines and require every declared capability.
pub const strict = @import("policy_options").strict;

/// Only call for a known missing capability, never for an assertion or unexpected I/O error.
pub fn missing(comptime scenario: []const u8, comptime reason: []const u8) error{
    SkipZigTest,
    MissingTestPrerequisite,
} {
    const label = if (strict) "REQUIRED" else "SKIP";
    std.debug.print("[{s}] {s}: {s}\n", .{ label, scenario, reason });
    return if (strict) error.MissingTestPrerequisite else error.SkipZigTest;
}

/// Create a fixture link. Only Windows denying this specific operation may be optional.
pub fn link(
    comptime scenario: []const u8,
    dir: std.Io.Dir,
    target: []const u8,
    name: []const u8,
    comptime kind: enum { file, directory },
) !void {
    if (builtin.os.tag != .windows)
        return dir.symLink(std.testing.io, target, name, .{ .is_directory = kind == .directory });

    // Win32 uses the caller's existing link privilege or Developer Mode. Zig 0.17's
    // direct reparse-point operation needs the privilege to be enabled beforehand.
    const a = std.testing.allocator;
    var storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = storage[0..try dir.realPath(std.testing.io, &storage)];
    const path = try std.Io.Dir.path.join(a, &.{ root, name });
    defer a.free(path);
    const link_w = try std.unicode.wtf8ToWtf16LeAllocZ(a, path);
    defer a.free(link_w);
    const target_w = try std.unicode.wtf8ToWtf16LeAllocZ(a, target);
    defer a.free(target_w);
    // Preserve relative targets (including '..' and dangling links) verbatim.
    std.mem.replaceScalar(u16, link_w, '/', '\\');
    std.mem.replaceScalar(u16, target_w, '/', '\\');
    const directory: u32 = 0x1;
    const allow_unprivileged_create: u32 = 0x2;
    const flags = allow_unprivileged_create | (if (kind == .directory) directory else 0);
    if (CreateSymbolicLinkW(link_w, target_w, flags).toBool()) return;
    const reason = "Windows " ++ @tagName(kind) ++ " symlink creation denied";
    return switch (std.os.windows.GetLastError()) {
        .PRIVILEGE_NOT_HELD => missing(scenario, reason ++ " (PermissionDenied)"),
        .ACCESS_DENIED => missing(scenario, reason ++ " (AccessDenied)"),
        else => |err| std.os.windows.unexpectedError(err),
    };
}

extern "kernel32" fn CreateSymbolicLinkW(
    link_name: [*:0]const u16,
    target: [*:0]const u16,
    flags: u32,
) callconv(.winapi) std.os.windows.BOOLEAN;
