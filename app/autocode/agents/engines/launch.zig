//! Find native executables on an absolute PATH entry or use an explicit override.
//! For recognized npm packages, invoke the JS entry with its runtime, never a shell shim.
const std = @import("std");
const events = @import("autocode_agent_events");
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;
const Map = std.process.Environ.Map;
const packages = @import("zigui_package_install");
const catalog = @import("catalog.zig");

pub const Resolved = struct { argv: []const []const u8, display: []const u8, managed: bool = false };

/// Allocations belong to the caller's arena.
pub fn resolve(gpa: Allocator, io: Io, env: *const Map, config: ?Dir, backend: events.Backend) !Resolved {
    const names: struct { override: []const u8, exe: []const u8, args: []const []const u8 } = switch (backend) {
        .embedded => return error.UnsupportedBackend,
        .pi => .{ .override = "PI_EXECUTABLE", .exe = "pi.exe", .args = &.{ "--mode", "rpc" } },
        .omp => .{ .override = "OMP_EXECUTABLE", .exe = "omp.exe", .args = &.{ "--mode", "rpc-ui" } },
        .dsh => .{ .override = "DSH_EXECUTABLE", .exe = "dsh.exe", .args = &.{ "--profile", "acp" } },
    };
    if (env.get(names.override)) |override| {
        if (!qualified(override) or !std.ascii.endsWithIgnoreCase(override, ".exe")) return error.InvalidExecutable;
        if (!isFile(io, override)) return error.FileNotFound;
        return .{ .argv = try std.mem.concat(gpa, []const u8, &.{ &.{override}, names.args }), .display = override };
    }
    // Prefer the user's system OMP over AutoCode's pinned package.
    if (backend == .omp) if (try find(gpa, io, env, names.exe)) |exe| {
        return .{ .argv = try std.mem.concat(gpa, []const u8, &.{ &.{exe}, names.args }), .display = exe };
    };
    if (config) |dir| managed: {
        const info = dir.statFile(io, catalog.directory, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => break :managed,
            else => return err,
        };
        if (info.kind != .directory) return error.InstallationChanged;
        var root = try dir.openDir(io, catalog.directory, .{ .follow_symlinks = false });
        defer root.close(io);
        if ((try root.stat(io)).kind != .directory) return error.InstallationChanged;
        const script = (try packages.managed.locate(gpa, io, root, try catalog.spec(backend))) orelse break :managed;
        if (!std.ascii.endsWithIgnoreCase(script, ".js") and !std.ascii.endsWithIgnoreCase(script, ".mjs") and
            !std.ascii.endsWithIgnoreCase(script, ".cjs")) return error.InvalidExecutable;
        const runtime = (try find(gpa, io, env, try catalog.runtime(backend))) orelse return error.RuntimeMissing;
        return .{ .argv = try std.mem.concat(gpa, []const u8, &.{ &.{ runtime, script }, names.args }), .display = script, .managed = true };
    }
    if (backend != .omp) if (try find(gpa, io, env, names.exe)) |exe| {
        return .{ .argv = try std.mem.concat(gpa, []const u8, &.{ &.{exe}, names.args }), .display = exe };
    };
    const entries: []const []const u8 = switch (backend) {
        .embedded => unreachable,
        .pi => &.{
            "node_modules/@earendil-works/pi-coding-agent/dist/bundle/cli.js",
            "node_modules/@mariozechner/pi-coding-agent/dist/cli.js",
        },
        .omp => &.{"node_modules/@oh-my-pi/pi-coding-agent/dist/cli.js"},
        .dsh => &.{"node_modules/@deepseek-ai/dsh/lib/bin.js"},
    };
    for (entries) |entry| {
        if (try find(gpa, io, env, entry)) |script| {
            const executable = (try find(gpa, io, env, try catalog.runtime(backend))) orelse return error.FileNotFound;
            return .{ .argv = try std.mem.concat(gpa, []const u8, &.{ &.{ executable, script }, names.args }), .display = script };
        }
    }
    return error.FileNotFound;
}

/// Auto deliberately leaves OMP's own policy in charge; other options override it.
pub fn ompApprovalArgs(mode: events.OmpPermission) []const []const u8 {
    return switch (mode) {
        .ask => &.{ "--approval-mode", "always-ask" },
        .accept_edits => &.{ "--approval-mode", "write" },
        .auto => &.{},
        .full_access => &.{ "--approval-mode", "yolo" },
    };
}

fn qualified(path: []const u8) bool {
    if (std.mem.indexOfScalar(u8, path, 0) != null) return false;
    return std.fs.path.getWin32PathType(u8, path) == .drive_absolute;
}

fn isFile(io: std.Io, path: []const u8) bool {
    const info = Dir.cwd().statFile(io, path, .{}) catch return false;
    return info.kind == .file;
}

pub fn find(gpa: Allocator, io: Io, env: *const Map, name: []const u8) !?[]const u8 {
    var parts = std.mem.splitScalar(u8, env.get("PATH") orelse return null, ';');
    while (parts.next()) |part| {
        const dir = std.mem.trim(u8, part, " \t\"");
        if (!qualified(dir)) continue;
        const path = try Dir.path.join(gpa, &.{ dir, name });
        if (isFile(io, path)) return path;
        gpa.free(path);
    }
    return null;
}
