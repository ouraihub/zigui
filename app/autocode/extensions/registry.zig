//! The installed inventory under `<config>/extensions/`. Changes hold one exclusive lock,
//! stage a verified copy, and publish `index.json` last; startup only reads.
const std = @import("std");
const package = @import("package.zig");
const manifest = @import("manifest.zig");
const limits = @import("limits.zig");
const index = @import("index.zig");
const store = @import("store.zig");
const legacy = @import("legacy.zig");
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;

pub const Entry = index.Entry;
pub const root_name = "extensions";
const lock_name = "index.lock";

pub const Action = union(enum) {
    install: Install,
    enable: []const u8,
    disable: []const u8,
    uninstall: []const u8,
    /// Re-reads a dev extension from its recorded source directory.
    reinstall: []const u8,
};

/// The identity of the copy actually published by an install.
pub const InstalledTheme = struct {
    bytes: [manifest.max_id_bytes]u8 = undefined,
    len: usize,
    has_colors: bool,

    pub fn id(self: *const InstalledTheme) []const u8 {
        return self.bytes[0..self.len];
    }
};

pub const Install = struct {
    /// Source directory, relative to the current directory or absolute.
    path: []const u8,
    /// Lets an installed id be replaced, including by a different version.
    replace: bool = false,
    dev: bool = false,
    /// A catalog install must match the published package before the index can change.
    expected_digest: ?[32]u8 = null,
    /// Filled after publication when the installed package contributes color or icon themes.
    theme: ?*?InstalledTheme = null,
};

/// Consumer validation of the enabled packages a change would publish.
pub const Check = *const fn (gpa: Allocator, packs: []const package.Package) CheckError!void;
pub const CheckError = @import("language.zig").Error || @import("language.zig").syntax.Error ||
    error{ InvalidTheme, ThemeConflict, InvalidJson, InvalidSettings, InvalidIconTheme, LanguageServerConflict };

/// One package as startup sees it. `pack` is null when disabled or failed.
pub const Installed = struct {
    entry: Entry,
    pack: ?package.Package,
    /// Error name when the installed copy no longer matches the index.
    failure: ?[]const u8 = null,
};

pub const ReadError = package.Error || legacy.Error || index.ReadError;
pub const Error = ReadError || CheckError || store.Error || index.PublishError ||
    Dir.RealPathError || Io.File.LockError ||
    error{ Busy, AlreadyInstalled, NotInstalled, NotDevExtension, PackageDigestMismatch };

/// Reads the published inventory without writing. Before the first change after EXT01, the
/// legacy registry is read in its place. A tampered copy fails only its own entry.
pub fn snapshot(arena: Allocator, io: Io, config: Dir) ReadError![]const Installed {
    const root = config.openDir(io, root_name, .{ .follow_symlinks = false }) catch |err|
        switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
    defer if (root) |dir| dir.close(io);
    if (root == null or !index.exists(io, root.?)) return fromLegacy(arena, io, config);
    const entries = try index.read(arena, io, root.?);
    const result = try arena.alloc(Installed, entries.len);
    for (entries, result) |entry, *out| {
        out.* = .{ .entry = entry, .pack = null };
        if (!entry.enabled) continue;
        out.pack = store.load(arena, io, root.?, entry) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                out.failure = @errorName(err);
                continue;
            },
        };
    }
    return result;
}

fn fromLegacy(arena: Allocator, io: Io, config: Dir) ReadError![]const Installed {
    const packs = try legacy.read(arena, io, config) orelse return &.{};
    const entries = try legacyEntries(arena, io, packs);
    const result = try arena.alloc(Installed, packs.len);
    for (packs, entries, result) |item, entry, *out| {
        out.* = .{ .entry = entry, .pack = if (item.enabled) item.pack else null };
    }
    return result;
}

/// Compatibility entry point for callers that only validate package contributions.
pub fn change(gpa: Allocator, io: Io, config: Dir, action: Action, check: Check) Error!void {
    var candidate: std.heap.ArenaAllocator = .init(gpa);
    defer candidate.deinit();
    const Validation = struct {
        gpa: Allocator,
        check: Check,

        fn prepare(self: @This(), packs: []const package.Package) CheckError!void {
            try self.check(self.gpa, packs);
        }
    };
    try changePrepared(gpa, candidate.allocator(), io, config, action, Validation{
        .gpa = gpa,
        .check = check,
    }, Validation.prepare);
}

/// Under the inventory lock, calls `prepare(context, packs)` before changing the published
/// snapshot. Package data belongs to `candidate`; the callback's slice itself is transient.
/// The caller must discard its prepared state and arena if this returns an error.
pub fn changePrepared(
    gpa: Allocator,
    candidate: Allocator,
    io: Io,
    config: Dir,
    action: Action,
    context: anytype,
    comptime prepare: anytype,
) !void {
    const root = try config.createDirPathOpen(io, root_name, .{});
    defer root.close(io);
    const lock = try openLock(io, root);
    defer lock.close(io);
    if (!try lock.tryLock(io, .exclusive)) return error.Busy;
    defer lock.unlock(io);

    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const published = if (root.statFile(io, index.file_name, .{ .follow_symlinks = false })) |_| true else |err| switch (err) {
        error.FileNotFound => false,
        else => return err,
    };
    const migration = if (published) null else try legacy.read(candidate, io, config);
    const old = if (published) try index.read(arena, io, root) else try legacyEntries(arena, io, migration orelse &.{});
    {
        // Recovery may read a package just to check its digest; don't keep those bytes.
        var recovery: std.heap.ArenaAllocator = .init(gpa);
        defer recovery.deinit();
        try store.reconcile(recovery.allocator(), io, root, if (published) old else &.{});
    }
    var next: std.ArrayList(Entry) = .empty;
    try next.appendSlice(arena, old);
    const install: ?Install = switch (action) {
        .install => |options| options,
        .reinstall => |id| blk: {
            const entry = old[try find(old, id)];
            if (!entry.dev) return error.NotDevExtension;
            break :blk .{ .path = entry.source, .replace = true, .dev = true };
        },
        else => null,
    };
    const fresh = if (install) |options| try readInstall(arena, candidate, io, &next, options) else null;
    const removed: ?[]const u8 = switch (action) {
        .enable, .disable => |id| blk: {
            next.items[try find(old, id)].enabled = action == .enable;
            break :blk null;
        },
        .uninstall => |id| blk: {
            _ = next.orderedRemove(try find(old, id));
            break :blk id;
        },
        else => null,
    };
    const packs = try enabledPacks(arena, candidate, io, root, next.items, fresh, migration orelse &.{});
    {
        var servers: manifest.language_servers.Names = .{};
        defer servers.deinit(gpa);
        for (packs) |pack| for (pack.manifest.language_servers) |*server| {
            if (!try servers.admit(gpa, server)) return error.LanguageServerConflict;
        };
    }
    try prepare(context, packs);

    // Migration is part of the same commit. Until the index is published, the legacy
    // registry is authoritative; no packages were installed on disk after reconciliation.
    errdefer {
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        root.deleteTree(io, "staging") catch {};
        if (!published) root.deleteTree(io, "installed") catch {};
    }
    if (migration) |legacy_packs| for (legacy_packs) |item| {
        const id = item.pack.manifest.id;
        if (index.indexOf(next.items, id) == null) continue;
        if (fresh) |pack| if (std.mem.eql(u8, id, pack.manifest.id)) continue;
        try promote(gpa, io, root, item.pack);
    };

    if (published) if (removed) |id| try store.retire(arena, io, root, id);
    errdefer if (published) if (removed) |id| rollback(io, root, id, false);
    if (fresh) |pack| try promote(gpa, io, root, pack);
    errdefer if (published) if (fresh) |pack| rollback(io, root, pack.manifest.id, true);

    try index.publish(gpa, io, root, next.items);
    if (removed) |id| store.discard(arena, io, root, id);
    if (fresh) |pack| {
        const id = pack.manifest.id;
        store.discard(arena, io, root, id);
        if (install.?.theme) |out| {
            out.* = null;
            if (pack.theme_count != 0 or pack.icon_theme_count != 0) {
                var installed: InstalledTheme = .{ .len = id.len, .has_colors = pack.theme_count != 0 };
                @memcpy(installed.bytes[0..installed.len], id);
                out.* = installed;
            }
        }
    }
    if (migration != null) {
        config.deleteFile(io, legacy.file_name) catch {};
        config.deleteFile(io, legacy.lock_name) catch {};
    }
}

fn readInstall(
    arena: Allocator,
    candidate: Allocator,
    io: Io,
    next: *std.ArrayList(Entry),
    install: Install,
) Error!package.Package {
    var path_buffer: [Dir.max_path_bytes]u8 = undefined;
    const source = try openSource(io, install.path);
    defer source.close(io);
    const absolute = try arena.dupe(u8, path_buffer[0..try source.realPath(io, &path_buffer)]);
    const pack = try package.read(candidate, io, source);
    if (install.expected_digest) |expected| {
        if (!std.mem.eql(u8, &expected, &pack.digest)) return error.PackageDigestMismatch;
    }
    const entry = try index.entryFor(arena, io, pack, absolute, install.dev);
    if (index.indexOf(next.items, entry.id)) |at| {
        if (!install.replace) return error.AlreadyInstalled;
        next.items[at] = entry;
    } else {
        if (next.items.len == limits.max_packages) return error.LimitReached;
        try next.append(arena, entry);
    }
    return pack;
}

fn promote(gpa: Allocator, io: Io, root: Dir, pack: package.Package) Error!void {
    // Staging verifies a read-back copy, which never becomes part of the candidate.
    var work: std.heap.ArenaAllocator = .init(gpa);
    defer work.deinit();
    const arena = work.allocator();
    const staged = try store.stage(arena, io, root, pack);
    // `promote` must be able to restore the old path even if a rename fails.
    var paths: [5 * ("installed/".len + manifest.max_id_bytes)]u8 = undefined;
    var path_allocator: std.heap.FixedBufferAllocator = .init(&paths);
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    try store.promote(path_allocator.allocator(), io, root, staged, pack.manifest.id);
}

fn rollback(io: Io, root: Dir, id: []const u8, promoted: bool) void {
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    // Index publication may fail for lack of memory. Rollback must still have path storage.
    const path_max = "installed/".len + manifest.max_id_bytes;
    if (promoted) {
        var buffer: [path_max]u8 = undefined;
        const path = std.fmt.bufPrint(&buffer, "installed/{s}", .{id}) catch unreachable;
        root.deleteTree(io, path) catch {};
    }
    var paths: [2 * path_max]u8 = undefined;
    var path_allocator: std.heap.FixedBufferAllocator = .init(&paths);
    store.restore(path_allocator.allocator(), io, root, id);
}

/// The enabled packages after a change; `fresh` replaces the installed copy with its id.
/// Legacy packages are already in memory. Other copies that no longer load are left out:
/// startup reports them as failed.
fn enabledPacks(
    arena: Allocator,
    candidate: Allocator,
    io: Io,
    root: Dir,
    entries: []const Entry,
    fresh: ?package.Package,
    migrated: []const legacy.Pack,
) Error![]const package.Package {
    var result: std.ArrayList(package.Package) = .empty;
    entries: for (entries) |entry| {
        if (!entry.enabled) continue;
        if (fresh) |pack| if (std.mem.eql(u8, pack.manifest.id, entry.id)) {
            try result.append(arena, pack);
            continue;
        };
        for (migrated) |item| {
            if (!std.mem.eql(u8, item.pack.manifest.id, entry.id)) continue;
            try result.append(arena, item.pack);
            continue :entries;
        }
        const pack = store.load(candidate, io, root, entry) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => |failure| return failure,
            else => continue,
        };
        try result.append(arena, pack);
    }
    return result.items;
}

fn legacyEntries(arena: Allocator, io: Io, packs: []const legacy.Pack) (Allocator.Error || error{InvalidIndex})![]const Entry {
    const entries = try arena.alloc(Entry, packs.len);
    for (packs, entries, 0..) |item, *entry, i| {
        entry.* = try index.entryFor(arena, io, item.pack, "", false);
        if (index.indexOf(entries[0..i], entry.id) != null) return error.InvalidIndex;
        entry.enabled = item.enabled;
    }
    return entries;
}

fn openSource(io: Io, path: []const u8) Error!Dir {
    const cwd = Dir.cwd();
    if ((try cwd.statFile(io, path, .{ .follow_symlinks = false })).kind != .directory)
        return error.InvalidPackage;
    const dir = try cwd.openDir(io, path, .{ .follow_symlinks = false, .iterate = true });
    errdefer dir.close(io);
    if ((try dir.stat(io)).kind != .directory) return error.InvalidPackage;
    return dir;
}

fn find(entries: []const Entry, id: []const u8) error{NotInstalled}!usize {
    if (!manifest.validId(id)) return error.NotInstalled;
    return index.indexOf(entries, id) orelse error.NotInstalled;
}

fn openLock(io: Io, root: Dir) Error!Io.File {
    const options: Dir.OpenFileOptions = .{
        .mode = .read_write,
        .allow_directory = false,
        .follow_symlinks = false,
        .resolve_beneath = true,
    };
    const file = root.openFile(io, lock_name, options) catch |err| switch (err) {
        error.FileNotFound => root.createFile(io, lock_name, .{
            .read = true,
            .exclusive = true,
        }) catch |create_err| switch (create_err) {
            error.PathAlreadyExists => try root.openFile(io, lock_name, options),
            else => return create_err,
        },
        else => return err,
    };
    errdefer file.close(io);
    const info = try file.stat(io);
    if (info.kind != .file or info.nlink != 1) return error.InvalidPackage;
    return file;
}
