//! `extensions/index.json`: the published list of installed packages.
const std = @import("std");
const package = @import("package.zig");
const manifest = @import("manifest.zig");
const limits = @import("limits.zig");
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;

pub const file_name = "index.json";

/// One installed package. Strings borrow the arena that read the index.
pub const Entry = struct {
    id: []const u8,
    name: []const u8,
    version: []const u8,
    enabled: bool = true,
    /// Imported from a working directory that `reinstall` reads again.
    dev: bool = false,
    /// Absolute source directory at import; empty for migrated EXT01 packs.
    source: []const u8,
    /// Lowercase hex `package.digest` of the installed copy.
    sha256: []const u8,
    /// Unix seconds.
    installed_at: i64,
    provides: []const []const u8,
};

const Index = struct { index_version: u32, extensions: []const Entry };

pub const ReadError = package.ReadError || error{InvalidIndex};
pub const PublishError = Dir.CreateFileAtomicError || Io.File.Atomic.ReplaceError ||
    Io.File.SyncError || Io.File.Writer.Error || Allocator.Error || error{LimitReached};

/// The published entries; a missing index means none.
pub fn read(arena: Allocator, io: Io, root: Dir) ReadError![]const Entry {
    const bytes = package.readFile(arena, io, root, file_name, limits.max_index_bytes) catch |err|
        switch (err) {
            error.FileNotFound => return &.{},
            else => return err,
        };
    const parsed = std.json.parseFromSliceLeaky(Index, arena, bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidIndex,
    };
    if (parsed.index_version != 1 or parsed.extensions.len > limits.max_packages)
        return error.InvalidIndex;
    for (parsed.extensions, 0..) |entry, i| {
        if (!manifest.validId(entry.id) or entry.sha256.len != 64 or
            indexOf(parsed.extensions[0..i], entry.id) != null) return error.InvalidIndex;
    }
    return parsed.extensions;
}

/// Replaces the index atomically; readers see either the old or the new list.
pub fn publish(gpa: Allocator, io: Io, root: Dir, entries: []const Entry) PublishError!void {
    const bytes = try std.json.Stringify.valueAlloc(gpa, Index{
        .index_version = 1,
        .extensions = entries,
    }, .{ .whitespace = .indent_2 });
    defer gpa.free(bytes);
    if (bytes.len > limits.max_index_bytes) return error.LimitReached;
    var atomic = try root.createFileAtomic(io, file_name, .{ .replace = true });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, bytes);
    try atomic.file.sync(io);
    try atomic.replace(io);
}

pub fn exists(io: Io, root: Dir) bool {
    _ = root.statFile(io, file_name, .{ .follow_symlinks = false }) catch return false;
    return true;
}

pub fn indexOf(entries: []const Entry, id: []const u8) ?usize {
    for (entries, 0..) |entry, i| if (std.mem.eql(u8, entry.id, id)) return i;
    return null;
}

/// A new entry for a package just copied to `installed/<id>`.
pub fn entryFor(
    arena: Allocator,
    io: Io,
    pack: package.Package,
    source: []const u8,
    dev: bool,
) Allocator.Error!Entry {
    const hex = std.fmt.bytesToHex(pack.digest, .lower);
    var kinds: std.ArrayList([]const u8) = .empty;
    if (pack.theme_count != 0) try kinds.append(arena, "themes");
    if (pack.icon_theme_count != 0) try kinds.append(arena, "icon_themes");
    if (pack.languages.len != 0) try kinds.append(arena, "languages");
    if (pack.manifest.language_servers.len != 0) try kinds.append(arena, "language_servers");
    if (pack.manifest.keil_tasks) try kinds.append(arena, "embedded_tasks");
    return .{
        .id = pack.manifest.id,
        .name = pack.manifest.name,
        .version = pack.manifest.version,
        .dev = dev,
        .source = source,
        .sha256 = try arena.dupe(u8, &hex),
        .installed_at = Io.Clock.real.now(io).toSeconds(),
        .provides = kinds.items,
    };
}
