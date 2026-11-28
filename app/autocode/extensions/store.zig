//! Directory moves under `extensions/`: staged copies, backups and crash recovery.
//! Callers hold the inventory lock; `index.json` is the commit point.
const std = @import("std");
const package = @import("package.zig");
const index = @import("index.zig");
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;

pub const Error = Dir.CreateDirPathOpenError || Dir.RenameError || Dir.DeleteTreeError ||
    Dir.WriteFileError || Dir.Iterator.Error || package.Error || error{InvalidPackage};

/// Writes `pack.files` to `staging/<random>`, reads them back, and returns that path.
pub fn stage(arena: Allocator, io: Io, root: Dir, pack: package.Package) Error![]const u8 {
    var random: [8]u8 = undefined;
    io.random(&random);
    const name = try std.mem.concat(arena, u8, &.{ "staging/", &std.fmt.bytesToHex(random, .lower) });
    const dir = try root.createDirPathOpen(io, name, .{ .open_options = .{ .iterate = true } });
    defer dir.close(io);
    for (pack.files) |file| {
        if (std.fs.path.dirnamePosix(file.path)) |parent| try dir.createDirPath(io, parent);
        try dir.writeFile(io, .{ .sub_path = file.path, .data = file.bytes });
    }
    const copy = try package.read(arena, io, dir);
    if (!std.mem.eql(u8, &copy.digest, &pack.digest)) return error.InvalidPackage;
    return name;
}

/// Moves a staged copy to `installed/<id>`, keeping any previous copy in `backup/<id>`.
pub fn promote(arena: Allocator, io: Io, root: Dir, staged: []const u8, id: []const u8) Error!void {
    try retire(arena, io, root, id);
    root.rename(staged, root, try slot(arena, "installed", id), io) catch |err| {
        restore(arena, io, root, id);
        return err;
    };
}

/// Moves `installed/<id>` aside so that `restore` can bring it back.
pub fn retire(arena: Allocator, io: Io, root: Dir, id: []const u8) Error!void {
    try root.createDirPath(io, "installed");
    try root.createDirPath(io, "backup");
    const backup = try slot(arena, "backup", id);
    try root.deleteTree(io, backup);
    root.rename(try slot(arena, "installed", id), root, backup, io) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

/// Best effort: a failure leaves the backup for `reconcile` to retry under the next lock.
pub fn restore(arena: Allocator, io: Io, root: Dir, id: []const u8) void {
    const installed = slot(arena, "installed", id) catch return;
    const backup = slot(arena, "backup", id) catch return;
    _ = root.statFile(io, backup, .{ .follow_symlinks = false }) catch return;
    root.deleteTree(io, installed) catch return;
    root.rename(backup, root, installed, io) catch {};
}

/// Best effort; `reconcile` removes what remains.
pub fn discard(arena: Allocator, io: Io, root: Dir, id: []const u8) void {
    root.deleteTree(io, slot(arena, "backup", id) catch return) catch {};
}

/// Brings the directories back in line with the published index after an interrupted change:
/// drops staging, restores backups the index still needs, and removes unlisted copies.
pub fn reconcile(arena: Allocator, io: Io, root: Dir, entries: []const index.Entry) Error!void {
    try root.deleteTree(io, "staging");
    for (try names(arena, io, root, "backup")) |id| {
        const at = index.indexOf(entries, id) orelse {
            discard(arena, io, root, id);
            continue;
        };
        if (matches(arena, io, root, entries[at])) discard(arena, io, root, id) else restore(arena, io, root, id);
    }
    for (try names(arena, io, root, "installed")) |id| {
        if (index.indexOf(entries, id) == null) try root.deleteTree(io, try slot(arena, "installed", id));
    }
}

/// Reads `installed/<id>` and checks it against the recorded digest.
pub fn load(arena: Allocator, io: Io, root: Dir, entry: index.Entry) package.Error!package.Package {
    const dir = try root.openDir(io, try slot(arena, "installed", entry.id), .{
        .follow_symlinks = false,
        .iterate = true,
    });
    defer dir.close(io);
    const pack = try package.read(arena, io, dir);
    const hex = std.fmt.bytesToHex(pack.digest, .lower);
    if (!std.mem.eql(u8, pack.manifest.id, entry.id) or !std.mem.eql(u8, &hex, entry.sha256))
        return error.InvalidPackage;
    return pack;
}

fn matches(arena: Allocator, io: Io, root: Dir, entry: index.Entry) bool {
    _ = load(arena, io, root, entry) catch return false;
    return true;
}

fn names(arena: Allocator, io: Io, root: Dir, parent: []const u8) Error![]const []const u8 {
    const dir = root.openDir(io, parent, .{ .follow_symlinks = false, .iterate = true }) catch |err|
        switch (err) {
            error.FileNotFound => return &.{},
            else => return err,
        };
    defer dir.close(io);
    var result: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| try result.append(arena, try arena.dupe(u8, entry.name));
    return result.items;
}

fn slot(arena: Allocator, parent: []const u8, id: []const u8) Allocator.Error![]const u8 {
    return std.mem.concat(arena, u8, &.{ parent, "/", id });
}
