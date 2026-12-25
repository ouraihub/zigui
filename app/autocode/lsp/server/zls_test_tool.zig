//! Windows-only prerequisite for the real language-server integration test.
const std = @import("std");
const launch = @import("launch.zig");
const uri = @import("../protocol/uri.zig");
const Map = std.process.Environ.Map;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const override_key = "AUTOCODE_TEST_ZLS";
const pinned_version = "0.17.0";

/// Returns an arena-owned local path. Only absence on PATH is optional.
pub fn locate(arena: Allocator, io: Io, env: *const Map, dir: Io.Dir) !?[]const u8 {
    const configured = env.get(override_key);
    if (configured) |path| {
        if (uri.localPath(path) == null or !std.ascii.endsWithIgnoreCase(path, ".exe"))
            return error.InvalidZlsPath;
    }
    const command = configured orelse "zls.exe";
    const candidate = launch.resolve(arena, io, env, dir, dir, command) catch |err| {
        if (err == error.FileNotFound and configured == null) return null;
        return err;
    };
    return candidate.path;
}

/// Probe the same executable the session will use, with the isolated fixture environment.
pub fn checkVersion(
    a: Allocator,
    io: Io,
    env: *const Map,
    root: []const u8,
    path: []const u8,
    strict: bool,
) !void {
    var child_env = try launch.environment(a, env);
    defer child_env.deinit();
    const result = try std.process.run(a, io, .{
        .argv = &.{ path, "--version" },
        .cwd = .{ .path = root },
        .environ_map = &child_env,
        .stdout_limit = .limited(256),
        .stderr_limit = .limited(4096),
        .timeout = .{ .deadline = .fromNow(io, .{ .clock = .awake, .raw = .fromSeconds(5) }) },
    });
    defer a.free(result.stdout);
    defer a.free(result.stderr);
    if (!result.term.success()) return error.ZlsVersionProbeFailed;
    if (!compatible(result.stdout, strict)) {
        std.debug.print("Incompatible ZLS: use stable ZLS " ++ pinned_version ++ "\n", .{});
        return error.IncompatibleZlsVersion;
    }
}

fn compatible(output: []const u8, strict: bool) bool {
    const text = std.mem.trim(u8, output, " \t\r\n");
    if (strict) return std.mem.eql(u8, text, pinned_version);
    const version = std.SemanticVersion.parse(text) catch return false;
    const zig = @import("builtin").zig_version;
    return version.major == zig.major and version.minor == zig.minor and version.pre == null;
}

test "[integration] ZLS explicit path overrides PATH and never silently falls back" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    var env = Map.init(a);
    defer env.deinit();
    try env.put("PATH", ";.;relative");
    try t.expect(try locate(a, t.io, &env, tmp.dir) == null);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "zls.exe", .data = "path fixture" });
    try env.put("PATH", try std.fmt.allocPrint(a, ";. ;\"{s}\"", .{root}));
    const found = (try locate(a, t.io, &env, tmp.dir)).?;
    try t.expectEqualStrings(try tmp.dir.realPathFileAlloc(t.io, "zls.exe", a), found);
    for ([_][]const u8{ "", "zls.exe", "relative\\zls.exe", "C:\\tools\\zls.cmd" }) |bad| {
        try env.put(override_key, bad);
        try t.expectError(error.InvalidZlsPath, locate(a, t.io, &env, tmp.dir));
    }
    try env.put(override_key, try Io.Dir.path.join(a, &.{ root, "selected.exe" }));
    try t.expectError(error.FileNotFound, locate(a, t.io, &env, tmp.dir));
    try tmp.dir.writeFile(t.io, .{ .sub_path = "selected.exe", .data = "explicit fixture" });
    const selected = (try locate(a, t.io, &env, tmp.dir)).?;
    try t.expectEqualStrings(try tmp.dir.realPathFileAlloc(t.io, "selected.exe", a), selected);
}

test "[integration] ZLS daily permits compatible patches but strict pins the release" {
    const t = std.testing;
    try t.expect(compatible(pinned_version ++ "\r\n", true));
    const patch = std.fmt.comptimePrint("{d}.{d}.99", .{
        @import("builtin").zig_version.major,
        @import("builtin").zig_version.minor,
    });
    try t.expect(compatible(patch, false));
    try t.expect(!compatible(patch, true));
    for ([_][]const u8{ "", "invalid", "99.0.0", patch ++ "-dev", patch ++ "\nextra" }) |bad| {
        try t.expect(!compatible(bad, false));
        try t.expect(!compatible(bad, true));
    }
}
