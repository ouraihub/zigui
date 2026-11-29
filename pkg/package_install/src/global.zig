//! Confirmed global removal. Discovery and destination checks follow Rust's engine_uninstall.
const std = @import("std");
const identity = @import("spec.zig");
const run = @import("runner.zig").run;
const paths = @import("global_paths.zig");
const destination = @import("global_destination.zig");
const ownership = @import("global_ownership.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const path = std.fs.path;
const mem = std.mem;
const Map = std.process.Environ.Map;
const Runner = identity.Runner;
const Spec = identity.Spec;
const Digest = ownership.Digest;
const Destination = destination.Destination;
const exists = paths.exists;
const equalPath = paths.equalPath;
const requireFile = paths.requireFile;
const sameName = paths.sameName;
const remove_timeout = 120_000;

pub const Manager = destination.Manager;
pub const Tools = struct { npm: ?Runner = null, bun: ?Runner = null, pnpm: ?Runner = null };

/// A snapshot for confirmation, not permission to delete paths directly.
pub const Plan = struct {
    manager: Manager,
    root: []const u8,
    executable: []const u8,
    destination: Destination,
    tool: Runner,
    cwd: []const u8,
    package: []const u8,
    fingerprint: Digest,

    /// Exact argv, without a command shell. Bun's destination is pinned via its environment.
    pub fn command(self: Plan, a: Allocator) ![]const []const u8 {
        const prefix = self.destination.prefix;
        const bin = self.destination.bin;
        return destination.argv(a, self.tool, switch (self.manager) {
            .npm => &.{ "--global", "--prefix", prefix, "uninstall", "--ignore-scripts", self.package },
            .bun => &.{ "remove", "-g", "--ignore-scripts", self.package },
            .pnpm => &.{ "--global-dir", prefix, "--global-bin-dir", bin, "remove", "--global", "--ignore-scripts", self.package },
        });
    }
};

/// All retained allocations belong to the consumer's arena.
pub fn prepare(a: Allocator, io: Io, tools: Tools, env: *const Map, spec: Spec, executable: []const u8) !Plan {
    return prepareWithInvoke(a, io, tools, env, spec, executable, run);
}

fn prepareWithInvoke(a: Allocator, io: Io, tools: Tools, env: *const Map, spec: Spec, executable: []const u8, comptime invoke: anytype) !Plan {
    try spec.validate();
    try requireFile(io, executable);
    const exe = try a.dupe(u8, executable);
    const cwd = try currentDir(a, io);
    var clean = try cleanEnv(a, env);
    defer clean.deinit();
    return detect(a, io, tools, &clean, spec, exe, cwd, invoke);
}

/// Refresh and confirm again if any part of the ownership proof or destination changed.
pub fn remove(a: Allocator, io: Io, tools: Tools, env: *const Map, spec: Spec, plan: Plan) !void {
    return removeWithInvoke(a, io, tools, env, spec, plan, run);
}

fn removeWithInvoke(a: Allocator, io: Io, tools: Tools, env: *const Map, spec: Spec, plan: Plan, comptime invoke: anytype) !void {
    try spec.validate();
    try revalidate(a, io, spec, plan);
    const cwd = try currentDir(a, io);
    var clean = try cleanEnv(a, env);
    defer clean.deinit();
    const current = try detect(a, io, tools, &clean, spec, plan.executable, cwd, invoke);
    if (!mem.eql(u8, &current.fingerprint, &plan.fingerprint)) return error.InstallationChanged;
    if (current.manager == .bun) {
        try clean.put("BUN_INSTALL_GLOBAL_DIR", current.destination.prefix);
        try clean.put("BUN_INSTALL_BIN", current.destination.bin);
    }
    try destination.verifyDestination(a, io, &clean, current.manager, current.tool, current.cwd, current.destination, invoke);
    try revalidate(a, io, spec, current);
    const args = try current.command(a);
    const package_dir = try path.join(a, &.{ current.root, spec.package });
    defer a.free(package_dir);
    const companion = if (current.manager == .bun and sameName(path.extension(current.executable), ".exe"))
        try ownership.companionPath(a, current.executable)
    else
        null;
    defer if (companion) |file| a.free(file);
    defer a.free(args);
    a.free(try invoke(a, io, args, current.cwd, &clean, remove_timeout));

    if (try exists(io, package_dir)) return error.IncompleteRemoval;
    // A retained shim (including a dangling link) still occupies the selected bin.
    if (try exists(io, current.executable)) return error.IncompleteRemoval;
    if (companion) |file| if (try exists(io, file)) return error.IncompleteRemoval;
}

fn currentDir(a: Allocator, io: Io) ![]const u8 {
    const cwd = try std.process.currentPathAlloc(io, a);
    defer a.free(cwd);
    return identity.canonical(a, io, cwd);
}

fn cleanEnv(a: Allocator, env: *const Map) !Map {
    var clean: Map = .init(a);
    errdefer clean.deinit();
    var it = env.iterator();
    while (it.next()) |kv| {
        const key = kv.key_ptr.*;
        // Preserve config needed to discover the original installation; drop runtime injection.
        // Do not let a wrapper preload modules or substitute an external script runner.
        for ([_][]const u8{ "NODE_OPTIONS", "NODE_PATH", "BUN_OPTIONS", "NPM_CONFIG_NODE_OPTIONS", "NPM_CONFIG_ONLOAD_SCRIPT", "NPM_CONFIG_SCRIPT_SHELL" }) |blocked| {
            if (std.ascii.eqlIgnoreCase(key, blocked)) break;
        } else try clean.put(key, kv.value_ptr.*);
    }
    return clean;
}

fn detect(a: Allocator, io: Io, tools: Tools, env: *const Map, spec: Spec, exe: []const u8, cwd: []const u8, comptime invoke: anytype) !Plan {
    var claim: ?Plan = null;
    for ([_]Manager{ .npm, .bun, .pnpm }) |manager| {
        const supplied = switch (manager) {
            .npm => tools.npm,
            .bun => tools.bun,
            .pnpm => tools.pnpm,
        } orelse continue;
        const found = probe(a, io, env, spec, exe, cwd, manager, supplied, invoke) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => return err,
            // Like Rust, a failing tool makes no claim; never relay its output.
            else => continue,
        };
        if (found) |candidate| {
            if (claim != null) return error.AmbiguousInstallation;
            claim = candidate;
        }
    }
    var plan = claim orelse return error.UnverifiedInstallation;
    plan.package = try a.dupe(u8, spec.package);
    return plan;
}

fn probe(a: Allocator, io: Io, env: *const Map, spec: Spec, exe: []const u8, cwd: []const u8, manager: Manager, supplied: Runner, comptime invoke: anytype) !?Plan {
    const tool = try destination.canonicalRunner(a, io, supplied);
    const dest = try destination.queriedDestination(a, io, manager, tool, cwd, env, invoke);
    const fingerprint = try ownership.prove(a, io, spec, exe, cwd, manager, tool, dest) orelse return null;
    return .{
        .manager = manager,
        .root = dest.root,
        .executable = exe,
        .destination = dest,
        .tool = tool,
        .cwd = cwd,
        .package = spec.package,
        .fingerprint = fingerprint,
    };
}

fn revalidate(a: Allocator, io: Io, spec: Spec, plan: Plan) !void {
    if (!equalPath(plan.root, plan.destination.root) or !mem.eql(u8, plan.package, spec.package)) return error.InstallationChanged;
    const fingerprint = (ownership.prove(a, io, spec, plan.executable, plan.cwd, plan.manager, plan.tool, plan.destination) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => return err,
        else => return error.InstallationChanged,
    }) orelse return error.InstallationChanged;
    if (!mem.eql(u8, &fingerprint, &plan.fingerprint)) return error.InstallationChanged;
}

/// Inject synthetic managers only in tests.
pub const test_api = if (@import("builtin").is_test) struct {
    pub const prepareWith = prepareWithInvoke;
    pub const removeWith = removeWithInvoke;
} else struct {};

test {
    _ = @import("global_test.zig");
}
