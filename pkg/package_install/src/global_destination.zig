//! Query and verify the package manager’s global destination.
const std = @import("std");
const builtin = @import("builtin");
const identity = @import("spec.zig");
const paths = @import("global_paths.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const path = std.fs.path;
const mem = std.mem;
const Map = std.process.Environ.Map;
const Runner = identity.Runner;
const absolute = paths.absolute;
const canonicalFile = paths.canonicalFile;
const equalPath = paths.equalPath;
const isJs = paths.isJs;
const sameName = paths.sameName;
const query_timeout = 15_000;

pub const Manager = enum { npm, bun, pnpm };
pub const Destination = struct {
    root: []const u8,
    bin: []const u8,
    prefix: []const u8,
};

pub fn argv(a: Allocator, tool: Runner, args: []const []const u8) ![]const []const u8 {
    const head = [2][]const u8{ tool.exe, tool.prefix orelse "" };
    return mem.concat(a, []const u8, &.{ head[0..if (tool.prefix == null) 1 else 2], args });
}

pub fn canonicalRunner(a: Allocator, io: Io, tool: Runner) !Runner {
    const exe = try canonicalFile(a, io, tool.exe);
    if (!std.ascii.endsWithIgnoreCase(exe, ".exe")) return error.UnverifiedManager;
    const prefix = if (tool.prefix) |script| try canonicalFile(a, io, script) else null;
    if (prefix) |script| if (!isJs(script)) return error.UnverifiedManager;
    return .{ .exe = exe, .prefix = prefix };
}

fn query(a: Allocator, io: Io, tool: Runner, cwd: []const u8, env: *const Map, args: []const []const u8, comptime invoke: anytype) ![]u8 {
    const command = try argv(a, tool, args);
    defer a.free(command);
    return invoke(a, io, command, cwd, env, query_timeout);
}

pub fn pathLine(output: []const u8) ![]const u8 {
    if (!std.unicode.utf8ValidateSlice(output)) return error.InvalidManagerOutput;
    var lines = mem.tokenizeScalar(u8, output, '\n');
    var found: ?[]const u8 = null;
    while (lines.next()) |raw| {
        const line = mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        if (found != null or !absolute(line)) return error.InvalidManagerOutput;
        found = line;
    }
    return found orelse error.InvalidManagerOutput;
}

fn decimal(value: []const u8) bool {
    if (value.len == 0) return false;
    for (value) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

fn bunDir(output: []const u8) ![]const u8 {
    if (!std.unicode.utf8ValidateSlice(output)) return error.InvalidManagerOutput;
    var lines = mem.tokenizeScalar(u8, output, '\n');
    while (lines.next()) |raw| {
        const line = mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        const marker = " node_modules (";
        const end = mem.lastIndexOf(u8, line, marker) orelse return error.InvalidManagerOutput;
        const count = mem.cutSuffix(u8, line[end + marker.len ..], ")") orelse return error.InvalidManagerOutput;
        if (!decimal(count) or !absolute(line[0..end])) return error.InvalidManagerOutput;
        return line[0..end];
    }
    return error.InvalidManagerOutput;
}

pub fn reportedRoot(a: Allocator, io: Io, manager: Manager, output: []const u8) ![]const u8 {
    const reported = if (manager == .bun) try path.join(a, &.{ try bunDir(output), "node_modules" }) else try pathLine(output);
    defer if (manager == .bun) a.free(reported);
    const root = try identity.canonical(a, io, reported);
    if (!sameName(path.basename(root), "node_modules")) return error.UnverifiedInstallation;
    return root;
}

pub fn queriedDestination(a: Allocator, io: Io, manager: Manager, tool: Runner, cwd: []const u8, env: *const Map, comptime invoke: anytype) !Destination {
    const root_output = try query(a, io, tool, cwd, env, switch (manager) {
        .bun => &.{ "pm", "ls", "-g" },
        else => &.{ "root", "-g" },
    }, invoke);
    defer a.free(root_output);
    const root = try reportedRoot(a, io, manager, root_output);
    const parent = path.dirname(root) orelse return error.UnverifiedInstallation;
    const prefix = switch (manager) {
        .npm => if (sameName(path.basename(parent), "lib")) path.dirname(parent) orelse return error.UnverifiedInstallation else parent,
        .bun => parent,
        .pnpm => if (decimal(path.basename(parent))) path.dirname(parent) orelse return error.UnverifiedInstallation else parent,
    };
    const bin = if (manager == .npm) blk: {
        if (builtin.os.tag == .windows) break :blk prefix;
        const joined = try path.join(a, &.{ prefix, "bin" });
        defer a.free(joined);
        break :blk try identity.canonical(a, io, joined);
    } else blk: {
        const output = try query(a, io, tool, cwd, env, if (manager == .bun) &.{ "pm", "bin", "-g" } else &.{ "bin", "-g" }, invoke);
        defer a.free(output);
        break :blk try identity.canonical(a, io, try pathLine(output));
    };
    return .{ .root = root, .bin = bin, .prefix = prefix };
}

pub fn verifyDestination(a: Allocator, io: Io, env: *const Map, manager: Manager, tool: Runner, cwd: []const u8, d: Destination, comptime invoke: anytype) !void {
    const args: []const []const u8 = switch (manager) {
        .npm => &.{ "--global", "--prefix", d.prefix, "root" },
        .bun => &.{ "pm", "ls", "-g" },
        .pnpm => &.{ "--global-dir", d.prefix, "--global-bin-dir", d.bin, "root", "-g" },
    };
    const output = try query(a, io, tool, cwd, env, args, invoke);
    defer a.free(output);
    const root = try reportedRoot(a, io, manager, output);
    if (!equalPath(root, d.root)) return error.InstallationChanged;

    if (manager == .npm) return;
    const bin_args: []const []const u8 = switch (manager) {
        .npm => unreachable,
        .bun => &.{ "pm", "bin", "-g" },
        .pnpm => &.{ "--global-dir", d.prefix, "--global-bin-dir", d.bin, "bin", "-g" },
    };
    const bin_output = try query(a, io, tool, cwd, env, bin_args, invoke);
    defer a.free(bin_output);
    const bin = try identity.canonical(a, io, try pathLine(bin_output));
    if (!equalPath(bin, d.bin)) return error.InstallationChanged;
}
