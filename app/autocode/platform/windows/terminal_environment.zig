//! Child-only environment overrides and Windows virtual environment projection.
const std = @import("std");
const Environ = std.process.Environ;
const w = std.os.windows;
const settings = @import("autocode_settings_contract");

/// Borrowed child-only environment inputs, never used to resolve the shell.
pub const Projection = struct {
    base_env: ?*const Environ.Map = null,
    env: []const settings.Terminal.Variable = &.{},
    venv: ?[]const u8 = null,
};

/// Returns an owned block to wipe and deinit after launch, or null to inherit.
pub fn childEnvironment(gpa: std.mem.Allocator, options: Projection) !?Environ.WindowsBlock {
    if (options.env.len == 0 and options.venv == null) {
        const base = options.base_env orelse return null;
        return try environmentBlock(gpa, base);
    }

    var env = if (options.base_env) |base|
        try base.clone(gpa)
    else
        try (Environ{ .block = .global }).createMap(gpa);
    defer env.deinit();
    var project_path = true;
    var project_virtual_env = true;
    var clear_python_home = true;
    for (options.env) |variable| {
        if (!Environ.Map.validateKeyForPut(variable.name) or variable.name[0] == '=')
            return error.InvalidEnvironmentVariable;
        try env.put(variable.name, variable.value);
        // Case-insensitive explicit overrides also win when set to an empty value.
        if (w.eqlIgnoreCaseWtf8(variable.name, "PATH")) project_path = false;
        if (w.eqlIgnoreCaseWtf8(variable.name, "VIRTUAL_ENV")) project_virtual_env = false;
        if (w.eqlIgnoreCaseWtf8(variable.name, "PYTHONHOME")) clear_python_home = false;
    }
    if (options.venv) |root| {
        if (project_virtual_env) try env.put("VIRTUAL_ENV", root);
        if (clear_python_home) _ = env.swapRemove("PYTHONHOME");
        if (project_path) {
            const path = env.get("PATH") orelse "";
            const projected = try std.mem.concat(gpa, u8, &.{
                root,
                "\\Scripts",
                if (path.len == 0) "" else ";",
                path,
            });
            errdefer gpa.free(projected);
            const key = try gpa.dupe(u8, "PATH");
            errdefer gpa.free(key);
            try env.putMove(key, projected);
        }
    }
    return try environmentBlock(gpa, &env);
}

fn environmentBlock(gpa: std.mem.Allocator, env: *const Environ.Map) !Environ.WindowsBlock {
    for (env.values()) |value| {
        if (std.mem.findScalar(u8, value, 0) != null) return error.InvalidEnvironmentVariable;
    }
    return env.createWindowsBlock(gpa, .{});
}

test "Windows venv affects only the child environment and explicit variables win" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "venv/Scripts");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "venv/pyvenv.cfg", .data = "home = C:\\Python\n" });
    try tmp.dir.writeFile(t.io, .{
        .sub_path = "venv/Scripts/python.exe",
        .data = "not executable",
    });
    try tmp.dir.writeFile(t.io, .{
        .sub_path = "venv/Scripts/zigui-venv-shell-test.exe",
        .data = "not executable",
    });
    const root = try tmp.dir.realPathFileAlloc(t.io, "venv", t.allocator);
    defer t.allocator.free(root);

    var base: Environ.Map = .init(t.allocator);
    defer base.deinit();
    try base.put("Path", "C:\\Tools");
    try base.put("PythonHome", "C:\\Python");
    try base.put("VIRTUAL_ENV", "C:\\old-venv");
    var options: Projection = .{ .base_env = &base, .venv = root };
    const projected = (try childEnvironment(t.allocator, options)).?;
    defer projected.deinit(t.allocator);
    var actual: Environ.Map = .init(t.allocator);
    defer actual.deinit();
    try actual.putWindowsBlock(projected.view());
    const expected_path = try std.mem.concat(t.allocator, u8, &.{ root, "\\Scripts;C:\\Tools" });
    defer t.allocator.free(expected_path);
    try t.expectEqualStrings(expected_path, actual.get("Path").?);
    try t.expectEqualStrings(root, actual.get("VIRTUAL_ENV").?);
    try t.expect(!actual.contains("PYTHONHOME"));
    try t.expectEqualStrings("C:\\Tools", base.get("PATH").?);
    try t.expectEqualStrings("C:\\old-venv", base.get("VIRTUAL_ENV").?);
    try t.expectEqualStrings("C:\\Python", base.get("PYTHONHOME").?);

    const shell = @import("terminal_shell.zig");
    try t.expectError(error.ShellProgramNotFound, shell.resolveShell(t.allocator, t.io, .{
        .shell = .{ .program = .{ .program = "zigui-venv-shell-test" } },
    }));

    const unchanged = (try childEnvironment(t.allocator, .{ .base_env = &base })).?;
    defer unchanged.deinit(t.allocator);
    actual.clearRetainingCapacity();
    try actual.putWindowsBlock(unchanged.view());
    try t.expectEqualStrings("C:\\Tools", actual.get("PATH").?);
    try t.expectEqualStrings("C:\\old-venv", actual.get("VIRTUAL_ENV").?);
    try t.expectEqualStrings("C:\\Python", actual.get("PYTHONHOME").?);

    options.env = &.{
        .{ .name = "pAtH", .value = "" },
        .{ .name = "Virtual_Env", .value = "explicit venv" },
        .{ .name = "pythonhome", .value = "explicit home" },
    };
    const overridden = (try childEnvironment(t.allocator, options)).?;
    defer overridden.deinit(t.allocator);
    actual.clearRetainingCapacity();
    try actual.putWindowsBlock(overridden.view());
    try t.expectEqualStrings("", actual.get("PATH").?);
    try t.expectEqualStrings("explicit venv", actual.get("VIRTUAL_ENV").?);
    try t.expectEqualStrings("explicit home", actual.get("PYTHONHOME").?);
}
