//! Installs and removes packages only in an already-open, dedicated private directory.
const builtin = @import("builtin");
const std = @import("std");
const metadata = @import("spec.zig");
const run = @import("runner.zig").run;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;
const File = Io.File;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Spec = metadata.Spec;
const Runner = metadata.Runner;

pub const Manager = enum { npm, bun };
const max_manifest_bytes = 256 * 1024;
const no_follow: Dir.StatFileOptions = .{ .follow_symlinks = false };

/// A confirmation snapshot. `entry` and any other allocations belong to the
/// consumer's arena, which must outlive `remove`. No paths here authorize deletion.
pub const Plan = struct {
    entry: []u8,
    root_inode: File.INode,
    spec_digest: Digest,
    evidence: Evidence,
};

const Digest = [Sha256.digest_length]u8;
const Evidence = struct {
    slot_inode: File.INode,
    package_inode: File.INode,
    manifest: Fingerprint,
    bin: Fingerprint,
};
const Fingerprint = struct {
    stamp: Stamp,
    digest: Digest,
};
const Stamp = struct {
    inode: File.INode,
    size: u64,
    mtime: Io.Timestamp,
    ctime: Io.Timestamp,

    fn init(stat: File.Stat) Stamp {
        return .{ .inode = stat.inode, .size = stat.size, .mtime = stat.mtime, .ctime = stat.ctime };
    }
};
const Directory = struct {
    dir: Dir,
    inode: File.INode,
};

/// Returns the owned canonical bin for the exact pin, or null if no valid
/// installation could be found. The directory handle is borrowed throughout.
pub fn locate(a: Allocator, io: Io, root: Dir, spec: Spec) !?[]u8 {
    try validateSpec(spec);
    const slot = openDirectory(io, root, spec.id, false) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.SymLinkLoop, error.InvalidPackageEntry => return null,
        else => |e| return e,
    };
    defer slot.dir.close(io);
    const result = inspect(a, io, slot, spec, .locate) catch |err| switch (err) {
        error.FileNotFound,
        error.NotDir,
        error.IsDir,
        error.SymLinkLoop,
        error.InvalidPackageEntry,
        error.PackageVersionMismatch,
        error.InstallationChanged,
        => return null,
        else => |e| return e,
    };
    const entry = result.entry.?;
    errdefer a.free(entry);
    if (!try matchesDirectory(io, root, spec.id, slot.inode)) {
        a.free(entry);
        return null;
    }
    return entry;
}

/// Stages a local, script-free install and publishes only a validated result.
/// An occupied destination is never overwritten, even if it is not an installation.
pub fn install(a: Allocator, io: Io, root: Dir, spec: Spec, manager: Manager, runner: Runner, env: *const std.process.Environ.Map) !void {
    try validateSpec(spec);
    if (try exists(io, root, spec.id)) return error.AlreadyInstalled;

    var stage_name: [stage_prefix.len + random_hex_len]u8 = undefined;
    const stage = try createStage(io, root, &stage_name);
    errdefer {
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        deleteOwnedTree(io, root, &stage_name, stage.inode) catch {};
    }
    defer stage.dir.close(io);

    {
        const manifest = try stage.dir.createFile(io, "package.json", .{
            .exclusive = true,
            .permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600),
        });
        defer manifest.close(io);
        try manifest.writeStreamingAll(io, "{\"private\":true}\n");
    }
    var path_buffer: [Dir.max_path_bytes]u8 = undefined;
    const cwd = path_buffer[0..try stage.dir.realPath(io, &path_buffer)];
    if (!try matchesDirectory(io, root, &stage_name, stage.inode)) return error.InstallationChanged;
    const pin = try std.fmt.allocPrint(a, "{s}@{s}", .{ spec.package, spec.version });
    defer a.free(pin);
    var argv: [12][]const u8 = undefined;
    argv[0] = runner.exe;
    var len: usize = 1;
    if (runner.prefix) |prefix| {
        argv[len] = prefix;
        len += 1;
    }
    const args: []const []const u8 = switch (manager) {
        .npm => &.{ "install", "--ignore-scripts", "--save-exact", "--omit=dev", "--no-audit", "--no-fund", pin },
        .bun => &.{ "add", "--ignore-scripts", "--exact", pin },
    };
    @memcpy(argv[len..][0..args.len], args);
    len += args.len;

    var local_env = try env.clone(a);
    defer local_env.deinit();
    for ([_][]const u8{ "NODE_OPTIONS", "NODE_PATH", "BUN_OPTIONS", "NPM_CONFIG_NODE_OPTIONS", "NPM_CONFIG_ONLOAD_SCRIPT", "NPM_CONFIG_SCRIPT_SHELL" }) |key|
        _ = local_env.swapRemove(key);
    if (manager == .npm) {
        // Keep the install in the staging project even with a global npm preference.
        try local_env.put("npm_config_global", "false");
        try local_env.put("npm_config_location", "project");
        try local_env.put("npm_config_prefix", cwd);
        try local_env.put("npm_config_workspaces", "false");
    }
    const stdout = try run(a, io, argv[0..len], cwd, &local_env, 120_000);
    a.free(stdout);

    _ = try inspect(a, io, stage, spec, .validate);
    if (!try matchesDirectory(io, root, &stage_name, stage.inode)) return error.InstallationChanged;
    root.renamePreserve(&stage_name, root, spec.id, io) catch |err| switch (err) {
        error.PathAlreadyExists, error.DirNotEmpty => return error.AlreadyInstalled,
        error.AccessDenied => if (try exists(io, root, spec.id)) return error.AlreadyInstalled else return err,
        else => |e| return e,
    };
}

/// Snapshots the package and the exact bin to display before confirmation.
/// Allocate the plan in a consumer-owned arena and discard it after use.
pub fn prepare(a: Allocator, io: Io, root: Dir, spec: Spec) !Plan {
    try validateSpec(spec);
    const slot = openDirectory(io, root, spec.id, false) catch |err| switch (err) {
        error.FileNotFound => return error.NotInstalled,
        else => |e| return e,
    };
    defer slot.dir.close(io);
    const root_inode = (try root.stat(io)).inode;
    const current = try inspect(a, io, slot, spec, .prepare);
    errdefer a.free(current.entry.?);
    if (!try matchesDirectory(io, root, spec.id, slot.inode)) return error.InstallationChanged;
    return .{
        .entry = current.entry.?,
        .root_inode = root_inode,
        .spec_digest = specDigest(spec),
        .evidence = current.evidence.?,
    };
}

/// Revalidates before detaching the fixed slot. Rechecks the detached object
/// before recursively deleting it, so a replaced slot is not destroyed.
pub fn remove(a: Allocator, io: Io, root: Dir, spec: Spec, plan: Plan) !void {
    try validateSpec(spec);
    if ((try root.stat(io)).inode != plan.root_inode or !std.mem.eql(u8, &specDigest(spec), &plan.spec_digest))
        return error.InstallationChanged;
    const current = prepare(a, io, root, spec) catch |err| return revalidationError(err);
    defer a.free(current.entry);
    if (!std.mem.eql(u8, current.entry, plan.entry) or !std.meta.eql(current.evidence, plan.evidence))
        return error.InstallationChanged;

    // Once a rename succeeds, either finish deleting the checked tree or attempt
    // to put it back. Restoration also never replaces anything at the old name.
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    const detached = try detach(io, root, spec.id);
    {
        errdefer root.renamePreserve(&detached, root, spec.id, io) catch {};
        const slot = openDirectory(io, root, &detached, false) catch |err| return revalidationError(err);
        defer slot.dir.close(io);
        if (slot.inode != plan.evidence.slot_inode) return error.InstallationChanged;
        const moved = inspect(a, io, slot, spec, .revalidate) catch |err| return revalidationError(err);
        if (!std.meta.eql(moved.evidence.?, plan.evidence)) return error.InstallationChanged;
    }
    try deleteOwnedTree(io, root, &detached, plan.evidence.slot_inode);
}

fn revalidationError(err: anyerror) anyerror {
    return switch (err) {
        error.OutOfMemory, error.Canceled, error.SystemResources, error.Unexpected => err,
        else => error.InstallationChanged,
    };
}

fn validateSpec(spec: Spec) !void {
    try spec.validate();
    if (!safeComponent(spec.id)) return error.InvalidPackageSpec;
}

fn specDigest(spec: Spec) Digest {
    var hash: Sha256 = .init(.{});
    for ([_][]const u8{ spec.id, spec.package, spec.version, spec.bin }) |part| {
        hash.update(part);
        hash.update("\x00");
    }
    return hash.finalResult();
}

fn openDirectory(io: Io, parent: Dir, name: []const u8, iterate: bool) !Directory {
    const dir = try parent.openDir(io, name, .{ .follow_symlinks = false, .iterate = iterate });
    errdefer dir.close(io);
    const stat = try dir.stat(io);
    // Windows can return a handle to the reparse point itself; never traverse it.
    if (stat.kind != .directory) return error.InvalidPackageEntry;
    return .{ .dir = dir, .inode = stat.inode };
}

fn safeComponent(name: []const u8) bool {
    if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..") or
        std.mem.findAny(u8, name, "/\\:\x00") != null) return false;
    if (builtin.os.tag == .windows) {
        const last = name[name.len - 1];
        if (last == ' ' or last == '.') return false;
    }
    return true;
}

fn openPathDirectory(io: Io, start: Dir, path: []const u8) !Directory {
    var parent = start;
    var owned = false;
    errdefer if (owned) parent.close(io);
    var parts = std.mem.splitAny(u8, path, "/\\");
    while (parts.next()) |part| {
        if (!safeComponent(part)) return error.InvalidPackageEntry;
        const child = try openDirectory(io, parent, part, false);
        if (owned) parent.close(io);
        parent = child.dir;
        owned = true;
        if (parts.peek() == null) return child;
    }
    unreachable;
}

const Regular = struct {
    file: File,
    stamp: Stamp,
};

fn openRegular(io: Io, dir: Dir, name: []const u8) !Regular {
    if (!safeComponent(name)) return error.InvalidPackageEntry;
    const before = try dir.statFile(io, name, no_follow);
    if (before.kind != .file) return error.InvalidPackageEntry;
    const file = try dir.openFile(io, name, .{ .follow_symlinks = false, .allow_directory = false });
    errdefer file.close(io);
    const after = try file.stat(io);
    if (after.kind != .file or !std.meta.eql(Stamp.init(before), Stamp.init(after))) return error.InstallationChanged;
    return .{ .file = file, .stamp = .init(after) };
}

fn verifyUnchanged(io: Io, regular: Regular) !void {
    if (!std.meta.eql(regular.stamp, Stamp.init(try regular.file.stat(io)))) return error.InstallationChanged;
}

fn inside(path: []const u8, parent: []const u8) bool {
    if (path.len <= parent.len or !Dir.path.isSep(path[parent.len])) return false;
    const prefix = path[0..parent.len];
    return if (builtin.os.tag == .windows) std.os.windows.eqlIgnoreCaseWtf8(prefix, parent) else std.mem.eql(u8, prefix, parent);
}

const Inspection = struct {
    entry: ?[]u8,
    evidence: ?Evidence,
};
const InspectMode = enum { locate, prepare, revalidate, validate };

fn inspect(a: Allocator, io: Io, slot: Directory, spec: Spec, mode: InspectMode) !Inspection {
    const modules = try openDirectory(io, slot.dir, "node_modules", false);
    defer modules.dir.close(io);
    const package = try openPathDirectory(io, modules.dir, spec.package);
    defer package.dir.close(io);
    const manifest = try openRegular(io, package.dir, "package.json");
    defer manifest.file.close(io);
    if (manifest.stamp.size > max_manifest_bytes) return error.InvalidPackageEntry;
    const bytes = try a.alloc(u8, @intCast(manifest.stamp.size));
    defer a.free(bytes);
    if (try manifest.file.readPositionalAll(io, bytes, 0) != bytes.len) return error.InstallationChanged;
    try verifyUnchanged(io, manifest);
    const relative = metadata.binPath(a, bytes, spec, spec.version) catch |err| switch (err) {
        error.OutOfMemory, error.PackageVersionMismatch => |e| return e,
        else => return error.InvalidPackageEntry,
    };
    defer a.free(relative);

    const bin = bin: {
        const sep = std.mem.findLastAny(u8, relative, "/\\") orelse break :bin try openRegular(io, package.dir, relative);
        const parent = try openPathDirectory(io, package.dir, relative[0..sep]);
        defer parent.dir.close(io);
        break :bin try openRegular(io, parent.dir, relative[sep + 1 ..]);
    };
    defer bin.file.close(io);
    const evidence: ?Evidence = if (mode == .prepare or mode == .revalidate) evidence: {
        var manifest_digest: Digest = undefined;
        Sha256.hash(bytes, &manifest_digest, .{});
        break :evidence .{
            .slot_inode = slot.inode,
            .package_inode = package.inode,
            .manifest = .{ .stamp = manifest.stamp, .digest = manifest_digest },
            .bin = .{ .stamp = bin.stamp, .digest = try fileDigest(io, bin) },
        };
    } else null;

    var base: [Dir.max_path_bytes]u8 = undefined;
    var entry: [Dir.max_path_bytes]u8 = undefined;
    const path = entry[0..try bin.file.realPath(io, &entry)];
    if (!inside(path, base[0..try package.dir.realPath(io, &base)]) or
        !inside(path, base[0..try slot.dir.realPath(io, &base)])) return error.InvalidPackageEntry;
    return .{
        .entry = if (mode == .locate or mode == .prepare) try a.dupe(u8, path) else null,
        .evidence = evidence,
    };
}

fn fileDigest(io: Io, regular: Regular) !Digest {
    var hash: Sha256 = .init(.{});
    var buf: [16 * 1024]u8 = undefined;
    var offset: u64 = 0;
    while (offset < regular.stamp.size) {
        const count: usize = @intCast(@min(regular.stamp.size - offset, buf.len));
        if (try regular.file.readPositionalAll(io, buf[0..count], offset) != count) return error.InstallationChanged;
        hash.update(buf[0..count]);
        offset += count;
    }
    try verifyUnchanged(io, regular);
    return hash.finalResult();
}

fn exists(io: Io, root: Dir, name: []const u8) !bool {
    _ = root.statFile(io, name, no_follow) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => |e| return e,
    };
    return true;
}

fn matchesDirectory(io: Io, root: Dir, name: []const u8, inode: File.INode) !bool {
    const stat = root.statFile(io, name, no_follow) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => |e| return e,
    };
    return stat.kind == .directory and stat.inode == inode;
}

const stage_prefix = ".stage-";
const detach_prefix = ".remove-";
const random_hex_len = 32;

fn uniqueName(io: Io, comptime prefix: []const u8) ![prefix.len + random_hex_len]u8 {
    var random: [random_hex_len / 2]u8 = undefined;
    try io.randomSecure(&random);
    var name: [prefix.len + random_hex_len]u8 = undefined;
    @memcpy(name[0..prefix.len], prefix);
    name[prefix.len..].* = std.fmt.bytesToHex(random, .lower);
    return name;
}

fn createStage(io: Io, root: Dir, name: *[stage_prefix.len + random_hex_len]u8) !Directory {
    for (0..8) |_| {
        name.* = try uniqueName(io, stage_prefix);
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        root.createDir(io, name, if (builtin.os.tag == .windows) .default_dir else .fromMode(0o700)) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => |e| return e,
        };
        errdefer root.deleteDir(io, name) catch {};
        return openDirectory(io, root, name, false);
    }
    return error.PathAlreadyExists;
}

fn detach(io: Io, root: Dir, id: []const u8) ![detach_prefix.len + random_hex_len]u8 {
    for (0..8) |_| {
        const name = try uniqueName(io, detach_prefix);
        root.renamePreserve(id, root, &name, io) catch |err| switch (err) {
            error.PathAlreadyExists, error.DirNotEmpty => continue,
            error.AccessDenied => if (try exists(io, root, &name)) continue else return err,
            error.FileNotFound, error.NotDir => return error.InstallationChanged,
            else => |e| return e,
        };
        return name;
    }
    return error.PathAlreadyExists;
}

fn deleteOwnedTree(io: Io, root: Dir, name: []const u8, inode: File.INode) !void {
    {
        const owned = try openDirectory(io, root, name, true);
        defer owned.dir.close(io);
        if (owned.inode != inode) return error.InstallationChanged;
        try deleteContents(io, owned.dir, 0);
    }
    if (!try matchesDirectory(io, root, name, inode)) return error.InstallationChanged;
    try root.deleteDir(io, name);
}

const DeleteContentsError = Dir.Iterator.Error || Dir.OpenError || Dir.StatFileError ||
    Dir.DeleteFileError || Dir.DeleteDirError || error{ InvalidPackageEntry, InstallationChanged, PathTooDeep };

fn deleteContents(io: Io, dir: Dir, depth: usize) DeleteContentsError!void {
    // Bound recursive stack use even if the manager produced an abnormal tree.
    if (depth == 128) return error.PathTooDeep;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind == .directory) {
            {
                const child = try openDirectory(io, dir, entry.name, true);
                defer child.dir.close(io);
                try deleteContents(io, child.dir, depth + 1);
                if (!try matchesDirectory(io, dir, entry.name, child.inode)) return error.InstallationChanged;
            }
            try dir.deleteDir(io, entry.name);
        } else {
            // A Windows junction can have directory attributes, but iteration
            // classifies all reparse points as links. Unlink without traversal.
            dir.deleteFile(io, entry.name) catch |err| switch (err) {
                error.IsDir, error.NotDir => if (entry.kind == .sym_link) try dir.deleteDir(io, entry.name) else return err,
                else => |e| return e,
            };
        }
    }
}

test {
    _ = @import("managed_test.zig");
}
