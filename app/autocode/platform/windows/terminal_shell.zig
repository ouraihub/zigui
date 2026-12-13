//! Resolve Windows terminal executables against trusted system locations and the host PATH.
const std = @import("std");
const Environ = std.process.Environ;
const w = std.os.windows;
const api = @import("terminal_api.zig");
const settings = @import("autocode_settings_contract");

/// Borrowed lookup inputs only. The projected environment cannot participate in lookup.
pub const Lookup = struct {
    shell: settings.Terminal.Shell = .system,
    cwd: ?[]const u8 = null,
    workspace_root: ?[]const u8 = null,
};

/// Returns an owned absolute executable path; child environment overrides do not affect lookup.
pub fn resolveShell(gpa: std.mem.Allocator, io: std.Io, options: Lookup) ![]const u8 {
    switch (options.shell) {
        .system => {
            if (try installedPwsh(gpa)) |exe| return exe;
            if (try searchHostPath(gpa, io, options, "pwsh.exe")) |exe| return exe;
            const powershell = try systemPath(gpa, "\\WindowsPowerShell\\v1.0\\powershell.exe");
            errdefer gpa.free(powershell);
            if (try isExecutableFile(gpa, powershell)) return powershell;
            const cmd = try systemPath(gpa, "\\cmd.exe");
            gpa.free(powershell);
            return cmd;
        },
        .program => |program| {
            const exe = program.program;
            if (std.ascii.eqlIgnoreCase(exe, "cmd") or std.ascii.eqlIgnoreCase(exe, "cmd.exe"))
                return systemPath(gpa, "\\cmd.exe");
            if (std.ascii.eqlIgnoreCase(exe, "powershell") or
                std.ascii.eqlIgnoreCase(exe, "powershell.exe"))
                return systemPath(gpa, "\\WindowsPowerShell\\v1.0\\powershell.exe");
            if (std.ascii.eqlIgnoreCase(exe, "pwsh") or std.ascii.eqlIgnoreCase(exe, "pwsh.exe"))
                return (try installedPwsh(gpa)) orelse
                    (try searchHostPath(gpa, io, options, "pwsh.exe")) orelse
                    error.SystemShellNotFound;

            if (std.mem.findAny(u8, exe, "\x00\"") != null) return error.InvalidShellProgram;
            switch (std.fs.path.getWin32PathType(u8, exe)) {
                .drive_absolute, .unc_absolute => {
                    if (!std.ascii.eqlIgnoreCase(std.fs.path.extension(exe), ".exe"))
                        return error.InvalidShellProgram;
                    return gpa.dupe(u8, exe);
                },
                .relative => {
                    // Only plain names may be resolved on PATH; never resolve relative paths.
                    if (exe.len == 0 or std.mem.findAny(u8, exe, "\\/:") != null)
                        return error.InvalidShellProgram;
                    const ext = std.fs.path.extension(exe);
                    if (ext.len != 0 and !std.ascii.eqlIgnoreCase(ext, ".exe"))
                        return error.InvalidShellProgram;
                    const name = if (ext.len == 0)
                        try std.mem.concat(gpa, u8, &.{ exe, ".exe" })
                    else
                        exe;
                    defer if (ext.len == 0) gpa.free(name);
                    return (try searchHostPath(gpa, io, options, name)) orelse
                        error.ShellProgramNotFound;
                },
                else => return error.InvalidShellProgram,
            }
        },
    }
}

fn searchHostPath(
    gpa: std.mem.Allocator,
    io: std.Io,
    options: Lookup,
    name: []const u8,
) !?[]const u8 {
    // Read the host PATH, never the environment this launch will install in the child.
    const path = (Environ{ .block = .global }).getAlloc(gpa, "PATH") catch |err| switch (err) {
        error.EnvironmentVariableMissing => return null,
        else => |e| return e,
    };
    defer gpa.free(path);
    const buffer = try gpa.alloc(u8, 4 * path_capacity);
    defer gpa.free(buffer);
    const current = try realPath(io, ".", buffer[0..path_capacity]) orelse return null;
    const cwd = if (options.cwd) |path_to_check|
        try realPath(io, path_to_check, buffer[path_capacity..][0..path_capacity]) orelse
            return null
    else
        current;
    const workspace = if (options.workspace_root) |root|
        try realPath(io, root, buffer[2 * path_capacity ..][0..path_capacity]) orelse return null
    else
        null;
    return findOnPath(gpa, io, path, name, .{
        .dirs = &.{ current, cwd },
        .tree = workspace,
    }, buffer[3 * path_capacity ..]);
}

const path_capacity = w.PATH_MAX_WIDE * 3;

const ExcludedPaths = struct {
    dirs: []const []const u8 = &.{},
    tree: ?[]const u8 = null,
};

fn findOnPath(
    gpa: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    name: []const u8,
    excluded: ExcludedPaths,
    buffer: []u8,
) !?[]const u8 {
    var entries = std.mem.splitScalar(u8, path, ';');
    while (entries.next()) |entry| {
        const folder = std.mem.trim(u8, entry, " \t\"");
        switch (std.fs.path.getWin32PathType(u8, folder)) {
            .drive_absolute, .unc_absolute => {},
            else => continue, // Empty, relative, and drive-relative entries are never safe.
        }
        const exe = try std.fs.path.join(gpa, &.{ folder, name });
        defer gpa.free(exe);
        if (!try isExecutableFile(gpa, exe)) continue;
        if (try outsideWorkingDirs(io, folder, excluded, buffer, .directory) == null) continue;
        const resolved = try outsideWorkingDirs(io, exe, excluded, buffer, .executable) orelse
            continue;
        if (std.ascii.eqlIgnoreCase(std.fs.path.extension(resolved), ".exe"))
            return try gpa.dupe(u8, resolved);
    }
    return null;
}

fn realPath(io: std.Io, path: []const u8, buffer: []u8) !?[]const u8 {
    const len = std.Io.Dir.cwd().realPathFile(io, path, buffer) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return null,
    };
    return std.mem.trimEnd(u8, buffer[0..len], "\\/");
}

fn outsideWorkingDirs(
    io: std.Io,
    path: []const u8,
    excluded: ExcludedPaths,
    buffer: []u8,
    kind: enum { directory, executable },
) !?[]const u8 {
    const resolved = try realPath(io, path, buffer) orelse return null;
    const directory = switch (kind) {
        .directory => resolved,
        .executable => std.mem.trimEnd(
            u8,
            std.fs.path.dirnameWindows(resolved) orelse return null,
            "\\/",
        ),
    };
    for (excluded.dirs) |root| {
        if (w.eqlIgnoreCaseWtf8(directory, root)) return null;
    }
    if (excluded.tree) |root| {
        if (resolved.len >= root.len and
            (resolved.len == root.len or std.fs.path.isSep(resolved[root.len])) and
            w.eqlIgnoreCaseWtf8(resolved[0..root.len], root)) return null;
    }
    return resolved;
}

fn systemPath(gpa: std.mem.Allocator, suffix: []const u8) ![]const u8 {
    const dir = try std.unicode.wtf16LeToWtf8Alloc(gpa, w.getSystemDirectoryWtf16Le());
    defer gpa.free(dir);
    return std.mem.concat(gpa, u8, &.{ dir, suffix });
}

fn installedPwsh(gpa: std.mem.Allocator) !?[]const u8 {
    // Ask Windows for Program Files, not the user-configurable process or child PATH.
    const program_files = comptime w.GUID.parse("{905e63b6-c1bf-494e-b29c-65b732d3d21a}");
    var path: ?w.LPWSTR = null;
    const result = api.SHGetKnownFolderPath(&program_files, 0, null, &path);
    defer api.CoTaskMemFree(path);
    if (result < 0) return null;
    const dir = try std.unicode.wtf16LeToWtf8Alloc(gpa, std.mem.span(path orelse return null));
    defer gpa.free(dir);
    const exe = try std.mem.concat(gpa, u8, &.{ dir, "\\PowerShell\\7\\pwsh.exe" });
    errdefer gpa.free(exe);
    if (try isExecutableFile(gpa, exe)) return exe;
    gpa.free(exe);
    return null;
}

fn isExecutableFile(gpa: std.mem.Allocator, exe: []const u8) !bool {
    const path = try std.unicode.wtf8ToWtf16LeAllocZ(gpa, exe);
    defer gpa.free(path);
    const attrs = api.GetFileAttributesW(path.ptr);
    return attrs != 0xffffffff and attrs & 0x10 == 0;
}

test "shell search excludes working directories exactly and workspace trees recursively" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "workspace/bin");
    try tmp.dir.createDirPath(t.io, "workspace-other");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "workspace/probe.exe", .data = "" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "workspace/bin/probe.exe", .data = "" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "workspace-other/probe.exe", .data = "" });

    const root = try tmp.dir.realPathFileAlloc(t.io, "workspace", t.allocator);
    defer t.allocator.free(root);
    const blocked = try tmp.dir.realPathFileAlloc(t.io, "workspace/bin", t.allocator);
    defer t.allocator.free(blocked);
    const allowed = try tmp.dir.realPathFileAlloc(t.io, "workspace-other", t.allocator);
    defer t.allocator.free(allowed);
    const buffer = try t.allocator.alloc(u8, path_capacity);
    defer t.allocator.free(buffer);
    const path = try std.mem.join(t.allocator, ";", &.{ "", ".", "C:relative", blocked, allowed });
    defer t.allocator.free(path);

    const direct = try findOnPath(
        t.allocator,
        t.io,
        root,
        "probe.exe",
        .{ .dirs = &.{root} },
        buffer,
    );
    try t.expectEqual(@as(?[]const u8, null), direct);
    const nested = (try findOnPath(
        t.allocator,
        t.io,
        blocked,
        "probe.exe",
        .{ .dirs = &.{root} },
        buffer,
    )) orelse return error.TestUnexpectedResult;
    defer t.allocator.free(nested);
    try t.expectEqualStrings(blocked, std.fs.path.dirnameWindows(nested).?);

    const result = (try findOnPath(
        t.allocator,
        t.io,
        path,
        "probe.exe",
        .{ .tree = root },
        buffer,
    )) orelse return error.TestUnexpectedResult;
    defer t.allocator.free(result);
    try t.expectEqualStrings("probe.exe", std.fs.path.basenameWindows(result));
    try t.expectEqualStrings(allowed, std.fs.path.dirnameWindows(result).?);
}

test "system shell resolves to an absolute executable" {
    const t = std.testing;
    const exe = try resolveShell(t.allocator, t.io, .{});
    defer t.allocator.free(exe);
    try t.expect(std.fs.path.isAbsoluteWindows(exe));
    try t.expect(try isExecutableFile(t.allocator, exe));
    const name = std.fs.path.basenameWindows(exe);
    try t.expect(std.ascii.eqlIgnoreCase(name, "pwsh.exe") or
        std.ascii.eqlIgnoreCase(name, "powershell.exe") or std.ascii.eqlIgnoreCase(name, "cmd.exe"));
}
