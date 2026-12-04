//! Reads one extension directory: the manifest, its license, declared theme and icon theme
//! files, and the icon resources those icon themes reference. Nothing else is read.
const std = @import("std");
const manifest_mod = @import("manifest.zig");
const language = @import("language.zig");
const limits = @import("limits.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const Manifest = manifest_mod.Manifest;

/// A package-relative path with `/` separators, and its bytes.
pub const File = struct { path: []const u8, bytes: []const u8 };

/// Borrowed from the arena given to `read`.
pub const Package = struct {
    manifest: Manifest,
    /// Manifest, license, theme files, icon themes, language definitions, then icon resources:
    /// an installed copy contains, in that order.
    files: []const File,
    theme_count: usize = 0,
    icon_theme_count: usize = 0,
    languages: []const language.Definition = &.{},
    icon_resources: std.StringHashMapUnmanaged(usize) = .empty,
    /// SHA-256 over every file's path and bytes, in `files` order.
    digest: [Sha256.digest_length]u8,

    pub fn themes(p: Package) []const File {
        return if (p.theme_count == 0) &.{} else p.files[2..][0..p.theme_count];
    }

    pub fn iconThemes(p: Package) []const File {
        return if (p.icon_theme_count == 0) &.{} else p.files[2 + p.theme_count ..][0..p.icon_theme_count];
    }

    /// The bytes of a package-relative resource, or null.
    pub fn resource(p: Package, path: []const u8) ?[]const u8 {
        if (isBuiltinIcon(path)) return null;
        const at = p.icon_resources.get(iconResourcePath(path)) orelse return null;
        return p.files[at].bytes;
    }
};

pub const ReadError = Io.Dir.StatFileError || Io.File.OpenError || Io.File.StatError ||
    Io.File.Reader.Error || Allocator.Error || error{ InvalidPackage, StreamTooLong };
pub const Error = ReadError || manifest_mod.Error || language.Error || Io.Dir.OpenError || Io.Dir.Iterator.Error;

/// Paths Rust Autocode discovers without a manifest entry; this build cannot use them yet.
const undeclared = [_][]const u8{
    "extension.wasm", "Cargo.toml", "grammars", "snippets", "debug_adapter_schemas",
};

/// Bare `icons/` names retain the legacy built-in glyph convention. `./icons/`
/// explicitly names a resource relative to the extension root, as in Zed packages.
pub fn isBuiltinIcon(path: []const u8) bool {
    return std.mem.startsWith(u8, path, "icons/");
}

fn iconResourcePath(path: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, path, "./")) path[2..] else path;
}

/// Opens nothing outside `dir` and never follows links. Also reads installed copies.
pub fn read(arena: Allocator, io: Io, dir: Io.Dir) Error!Package {
    var budget: usize = limits.max_package_bytes;
    const manifest_bytes = try readFile(arena, io, dir, "extension.toml", limits.max_manifest_bytes);
    budget -= manifest_bytes.len;
    const manifest = try manifest_mod.parse(arena, manifest_bytes);
    for (undeclared) |name| {
        if (dir.statFile(io, name, .{ .follow_symlinks = false })) |_| {
            return error.UnsupportedPackage;
        } else |err| if (err != error.FileNotFound) return err;
    }
    if (manifest.languages.len == 0) {
        if (dir.statFile(io, "languages", .{ .follow_symlinks = false })) |_| {
            return error.UnsupportedPackage;
        } else |err| if (err != error.FileNotFound) return err;
    }
    var files: std.ArrayList(File) = .empty;
    try files.append(arena, .{ .path = "extension.toml", .bytes = manifest_bytes });
    // This host-owned adapter ships only a manifest, with no contributed assets.
    if (manifest.keil_tasks) {
        if (exists(io, dir, "themes") or exists(io, dir, "icon_themes")) return error.UnsupportedPackage;
        return .{ .manifest = manifest, .files = files.items, .digest = digest(files.items) };
    }
    for ([_][]const u8{ "LICENSE", "LICENSE.md" }) |name| {
        const bytes = readFile(arena, io, dir, name, limits.max_license_bytes) catch |err|
            switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };
        if (std.mem.trim(u8, bytes, " \t\r\n").len == 0 or !std.unicode.utf8ValidateSlice(bytes))
            return error.InvalidPackage;
        budget -= bytes.len;
        try files.append(arena, .{ .path = name, .bytes = bytes });
        break;
    } else return error.InvalidPackage;

    const wants_themes = if (manifest.themes) |list| list.len != 0 else exists(io, dir, "themes");
    var theme_count: usize = 0;
    if (wants_themes) {
        const themes = try openChild(io, dir, "themes");
        defer themes.close(io);
        for (try themeNames(arena, io, themes, "themes/", manifest.themes, limits.max_files)) |name| {
            const path = try std.mem.concat(arena, u8, &.{ "themes/", name });
            try files.append(arena, .{ .path = path, .bytes = try readPath(arena, io, dir, path, limits.max_data_bytes, &budget) });
            theme_count += 1;
        }
    }
    const icon_paths = manifest.icon_themes orelse blk: {
        if (!exists(io, dir, "icon_themes")) break :blk &.{};
        const folder = try openChild(io, dir, "icon_themes");
        defer folder.close(io);
        const names = try themeNames(arena, io, folder, "icon_themes/", null, limits.max_icon_theme_files);
        const paths = try arena.alloc([]const u8, names.len);
        for (paths, names) |*path, name| path.* = try std.mem.concat(arena, u8, &.{ "icon_themes/", name });
        break :blk paths;
    };
    for (icon_paths) |path| {
        if (!relativePath(path) or !std.mem.endsWith(u8, path, ".json")) return error.InvalidPackage;
        try files.append(arena, .{
            .path = path,
            .bytes = try readPath(arena, io, dir, path, limits.max_icon_theme_bytes, &budget),
        });
    }
    const icon_end = files.items.len;
    const languages = try arena.alloc(language.Definition, manifest.languages.len);
    for (manifest.languages, languages, 0..) |path, *definition, at| {
        if (!relativePath(path) or !std.mem.startsWith(u8, path, "languages/") or
            !std.mem.endsWith(u8, path, "/config.toml") or std.mem.count(u8, path, "/") != 2)
            return error.InvalidPackage;
        for (manifest.languages[0..at]) |prior| {
            if (std.ascii.eqlIgnoreCase(prior, path)) return error.InvalidPackage;
        }
        const bytes = try readPath(arena, io, dir, path, limits.max_manifest_bytes, &budget);
        definition.* = try language.parse(arena, bytes);
        definition.source_id = manifest.id;
        try files.append(arena, .{ .path = path, .bytes = bytes });
        const query_path = try std.mem.concat(arena, u8, &.{
            path[0 .. path.len - "config.toml".len], "highlights.scm",
        });
        const source = readPath(arena, io, dir, query_path, 32 * 1024, &budget) catch |err|
            switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };
        definition.highlights = source;
        try files.append(arena, .{ .path = query_path, .bytes = source });
    }
    if (theme_count + icon_paths.len + languages.len + manifest.language_servers.len == 0 or files.items.len > limits.max_files)
        return error.InvalidPackage;
    // Resources named by the icon themes, each read once, in first-reference order.
    var resources: std.StringHashMapUnmanaged(usize) = .empty;
    var scratch: std.heap.ArenaAllocator = .init(arena);
    defer scratch.deinit();
    for (2 + theme_count..icon_end) |i| {
        const root = std.json.parseFromSliceLeaky(std.json.Value, scratch.allocator(), files.items[i].bytes, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidPackage,
        };
        var paths: std.ArrayList([]const u8) = .empty;
        try collectPaths(scratch.allocator(), root, &paths);
        for (paths.items) |raw_path| {
            const path = iconResourcePath(raw_path);
            if (!relativePath(path) or !std.mem.endsWith(u8, path, ".svg")) return error.InvalidPackage;
            if (isBuiltinIcon(raw_path) or resources.contains(path)) continue;
            if (resources.count() == limits.max_icon_files) return error.InvalidPackage;
            const owned = try arena.dupe(u8, path);
            try resources.put(arena, owned, files.items.len);
            try files.append(arena, .{
                .path = owned,
                .bytes = try readPath(arena, io, dir, path, limits.max_icon_bytes, &budget),
            });
        }
        _ = scratch.reset(.retain_capacity);
    }
    return .{
        .manifest = manifest,
        .files = files.items,
        .theme_count = theme_count,
        .icon_theme_count = icon_paths.len,
        .languages = languages,
        .icon_resources = resources,
        .digest = digest(files.items),
    };
}

/// Every string under a `path`, `collapsed` or `expanded` key, as in Zed icon themes.
fn collectPaths(arena: Allocator, v: std.json.Value, out: *std.ArrayList([]const u8)) Allocator.Error!void {
    switch (v) {
        .object => |o| {
            var it = o.iterator();
            while (it.next()) |e| {
                const k = e.key_ptr.*;
                if (e.value_ptr.* == .string and (std.mem.eql(u8, k, "path") or
                    std.mem.eql(u8, k, "collapsed") or std.mem.eql(u8, k, "expanded")))
                {
                    try out.append(arena, e.value_ptr.string);
                } else try collectPaths(arena, e.value_ptr.*, out);
            }
        },
        .array => |a| for (a.items) |item| try collectPaths(arena, item, out),
        else => {},
    }
}

/// A package-relative path: `/`-separated, no drive, root, `..`, empty or dot segments.
pub fn relativePath(p: []const u8) bool {
    if (p.len == 0 or p.len > 256 or p[0] == '/' or std.mem.indexOfAny(u8, p, "\\:\x00") != null)
        return false;
    var parts = std.mem.splitScalar(u8, p, '/');
    var depth: usize = 0;
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..") or
            !validSegment(part)) return false;
        depth += 1;
    }
    return depth <= limits.max_path_depth;
}

/// Reads `path` through each directory without following links, charging `budget`.
fn readPath(arena: Allocator, io: Io, root: Io.Dir, path: []const u8, limit: usize, budget: *usize) Error![]u8 {
    var dir = root;
    var owned: ?Io.Dir = null;
    defer if (owned) |d| d.close(io);
    var parts = std.mem.splitScalar(u8, path, '/');
    var name = parts.first();
    while (parts.next()) |next| {
        const child = try openChild(io, dir, name);
        if (owned) |d| d.close(io);
        owned = child;
        dir = child;
        name = next;
    }
    const bytes = try readFile(arena, io, dir, name, @min(limit, budget.*));
    budget.* -= bytes.len;
    return bytes;
}

fn exists(io: Io, dir: Io.Dir, name: []const u8) bool {
    _ = dir.statFile(io, name, .{ .follow_symlinks = false }) catch return false;
    return true;
}

pub fn digest(files: []const File) [Sha256.digest_length]u8 {
    var hash: Sha256 = .init(.{});
    for (files) |file| {
        hash.update(file.path);
        hash.update(&.{0});
        var size: [8]u8 = undefined;
        std.mem.writeInt(u64, &size, file.bytes.len, .little);
        hash.update(&size);
        hash.update(file.bytes);
    }
    return hash.finalResult();
}

/// Declared basenames below `prefix`, or a bounded scan of JSON names in byte order.
fn themeNames(
    arena: Allocator,
    io: Io,
    themes: Io.Dir,
    prefix: []const u8,
    declared: ?[]const []const u8,
    max_names: usize,
) Error![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    if (declared) |paths| {
        for (paths) |path| {
            if (!std.mem.startsWith(u8, path, prefix)) return error.InvalidPackage;
            const name = path[prefix.len..];
            if (!validFile(name)) return error.InvalidPackage;
            for (names.items) |other| if (std.ascii.eqlIgnoreCase(name, other))
                return error.InvalidPackage;
            try names.append(arena, name);
        }
        return names.items;
    }
    var it = themes.iterate();
    var scanned: usize = 0;
    while (try it.next(io)) |entry| {
        scanned += 1;
        if (scanned > limits.max_scan_entries) return error.InvalidPackage;
        if (!std.mem.endsWith(u8, entry.name, ".json")) continue;
        if (entry.kind != .file or !validFile(entry.name)) return error.InvalidPackage;
        if (names.items.len == max_names) return error.InvalidPackage;
        for (names.items) |other| if (std.ascii.eqlIgnoreCase(entry.name, other))
            return error.InvalidPackage;
        try names.append(arena, try arena.dupe(u8, entry.name));
    }
    std.mem.sort([]const u8, names.items, {}, lessThan);
    return names.items;
}

/// Reads one validated basename from an already opened directory; returns arena-owned bytes.
pub fn readFile(arena: Allocator, io: Io, dir: Io.Dir, name: []const u8, limit: usize) ReadError![]u8 {
    if ((try dir.statFile(io, name, .{ .follow_symlinks = false })).kind != .file)
        return error.InvalidPackage;
    const file = try dir.openFile(io, name, .{
        .allow_directory = false,
        .follow_symlinks = false,
        .resolve_beneath = true,
    });
    defer file.close(io);
    const info = try file.stat(io);
    if (info.kind != .file or info.nlink != 1) return error.InvalidPackage;
    if (info.size > limit) return error.StreamTooLong;
    var buffer: [4096]u8 = undefined;
    var reader = file.reader(io, &buffer);
    return reader.interface.allocRemaining(arena, .limited(limit)) catch |err| switch (err) {
        error.ReadFailed => return reader.err.?,
        else => |other| return other,
    };
}

/// Opens a single child directory without resolving a symlink or junction at that name.
pub fn openChild(io: Io, parent: Io.Dir, name: []const u8) Error!Io.Dir {
    if ((try parent.statFile(io, name, .{ .follow_symlinks = false })).kind != .directory)
        return error.InvalidPackage;
    const dir = try parent.openDir(io, name, .{ .follow_symlinks = false, .iterate = true });
    errdefer dir.close(io);
    if ((try dir.stat(io)).kind != .directory) return error.InvalidPackage;
    return dir;
}

/// A literal `.json` basename below `themes/`.
fn validFile(name: []const u8) bool {
    return name.len > 5 and std.mem.endsWith(u8, name, ".json") and validSegment(name);
}

/// One path segment: no device alias, alternate stream, leading dot or trailing space.
fn validSegment(name: []const u8) bool {
    if (name.len == 0 or name.len > 128 or name[0] == '.') return false;
    for (name) |ch| if (!std.ascii.isAlphanumeric(ch) and
        std.mem.indexOfScalar(u8, "-_ .+@", ch) == null) return false;
    if (name[name.len - 1] == ' ' or name[name.len - 1] == '.') return false;
    const stem = name[0 .. std.mem.indexOfScalar(u8, name, '.') orelse name.len];
    if (!std.mem.eql(u8, stem, std.mem.trim(u8, stem, " "))) return false;
    for ([_][]const u8{ "con", "prn", "aux", "nul" }) |device| {
        if (std.ascii.eqlIgnoreCase(stem, device)) return false;
    }
    return !(stem.len == 4 and std.ascii.isDigit(stem[3]) and
        (std.ascii.eqlIgnoreCase(stem[0..3], "com") or std.ascii.eqlIgnoreCase(stem[0..3], "lpt")));
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}
