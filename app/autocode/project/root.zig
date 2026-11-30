//! Explicit-root, read-only workspace filesystem model.
//! Model owns the root handle and allocator-backed path copy. Snapshots own every byte they expose;
//! callers may read them concurrently after scan returns, but must not mutate or use after deinit.
const std = @import("std");
const builtin = @import("builtin");
const contract = @import("autocode_project_contract");
const text_search = @import("search.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;
const File = Io.File;

pub const Error = error{
    InvalidRoot,
    InvalidRelativePath,
    InvalidUtf8,
    TooLarge,
    NotFile,
    EntryLimitExceeded,
    ReadFailed,
    ScanFailed,
    Canceled,
} || Allocator.Error;

pub const Kind = contract.Kind;
pub const Entry = contract.Entry;
pub const SearchResult = contract.SearchResult;
pub const max_search_query = contract.max_search_query;
pub const git = @import("git.zig");
pub const editor_file = @import("editor_file.zig");

/// Limits a scan. `cancel` is an optional atomic flag owned by the worker; it is borrowed only
/// for the duration of `scan` and lets superseded work stop without touching UI state.
pub const ScanOptions = struct {
    max_depth: u16 = 32,
    max_entries: usize = 20_000,
    /// Counts even ignored directory entries, allowing callers to bound enumeration work.
    max_visited_entries: usize = std.math.maxInt(usize),
    /// Total bytes of retained relative paths, not counting the entry structs.
    max_path_bytes: usize = std.math.maxInt(usize),
    cancel: ?*const std.atomic.Value(bool) = null,
};

/// Owned, immutable scan result. Entry slices and their backing paths remain valid until deinit.
pub const Snapshot = struct {
    allocator: Allocator,
    entries: []Entry,

    pub fn deinit(self: *Snapshot) void {
        for (self.entries) |entry| self.allocator.free(entry.relative_path);
        self.allocator.free(self.entries);
        self.* = undefined;
    }

    pub fn items(self: *const Snapshot) []const Entry {
        return self.entries;
    }
};

/// Owns an explicitly selected root directory for read-only scans, previews and searches.
/// The model is confined to one worker thread; its owned results can cross threads.
pub const Model = struct {
    allocator: Allocator,
    io: Io,
    root_path: []u8,
    root: Dir,
    ignore_names: []const []const u8,

    pub const InitOptions = struct {
        /// Additional basename entries to omit. Built-ins are always omitted.
        ignore_names: []const []const u8 = &.{},
    };

    /// Opens an absolute root. Additional ignore names are borrowed until `deinit`.
    pub fn init(allocator: Allocator, io: Io, root_path: []const u8, options: InitOptions) Error!Model {
        if (!Dir.path.isAbsolute(root_path) or std.mem.indexOfScalar(u8, root_path, 0) != null)
            return error.InvalidRoot;
        if (!std.unicode.utf8ValidateSlice(root_path)) return error.InvalidUtf8;
        const owned = try allocator.dupe(u8, root_path);
        errdefer allocator.free(owned);
        const root = openDirectory(io, .cwd(), owned, true) catch return error.InvalidRoot;
        return .{
            .allocator = allocator,
            .io = io,
            .root_path = owned,
            .root = root,
            .ignore_names = options.ignore_names,
        };
    }

    pub fn deinit(self: *Model) void {
        self.root.close(self.io);
        self.allocator.free(self.root_path);
        self.* = undefined;
    }

    /// Scans at most `max_entries` rows and `max_depth` levels without following symlinks.
    pub fn scan(self: *Model, options: ScanOptions) Error!Snapshot {
        var builder: Builder = .{
            .allocator = self.allocator,
            .max_entries = options.max_entries,
            .visits_left = options.max_visited_entries,
            .path_bytes_left = options.max_path_bytes,
        };
        errdefer builder.deinit();
        const path = try self.allocator.dupe(u8, "");
        _ = try builder.addOwned(path, .directory, null, 0);
        try self.scanDir(&builder, self.root, "", 0, 0, options);
        // Sort by path components, so every directory's subtree stays contiguous.
        std.mem.sortUnstable(Entry, builder.entries.items, {}, lessEntry);
        var ancestors: [257]u32 = undefined;
        for (builder.entries.items, 0..) |*entry, i| {
            const depth = entry.depth;
            entry.parent = if (depth == 0) null else ancestors[depth - 1];
            ancestors[depth] = @intCast(i);
        }
        return .{
            .allocator = self.allocator,
            .entries = try builder.entries.toOwnedSlice(self.allocator),
        };
    }

    /// Reads a bounded regular file below the selected root, validates UTF-8, and returns an
    /// allocator-owned preview. The returned bytes are read-only by convention and never cached.
    pub fn readPreview(self: *Model, relative_path: []const u8, max_bytes: usize) Error![]u8 {
        try validateRelative(relative_path);
        return self.previewAt(self.root, relative_path, max_bytes, true);
    }

    /// Reads a bounded regular file below the selected root without interpreting its bytes.
    /// The path is still checked beneath the opened root and symlinks are not followed.
    pub fn readBinaryPreview(self: *Model, relative_path: []const u8, max_bytes: usize) Error![]u8 {
        try validateRelative(relative_path);
        return self.previewAt(self.root, relative_path, max_bytes, false);
    }

    /// Finds one literal match per line using ASCII case folding and UTF-8 text. The caller owns
    /// the result; `cancel` is borrowed only for the duration of the search.
    pub fn search(self: *Model, query: []const u8, cancel: ?*const std.atomic.Value(bool)) Error!SearchResult {
        return text_search.find(self, query, cancel);
    }

    fn previewAt(self: *Model, dir: Dir, path: []const u8, limit: usize, validate_utf8: bool) Error![]u8 {
        if (std.mem.indexOfScalar(u8, path, '/')) |end| {
            if (isIgnored(self.ignore_names, path[0..end])) return error.NotFile;
            const child = openDirectory(self.io, dir, path[0..end], false) catch
                return error.ReadFailed;
            defer child.close(self.io);
            return self.previewAt(child, path[end + 1 ..], limit, validate_utf8);
        }
        if (isIgnored(self.ignore_names, path)) return error.NotFile;
        const before = dir.statFile(self.io, path, .{ .follow_symlinks = false }) catch
            return error.ReadFailed;
        if (before.kind != .file) return error.NotFile;
        const file = dir.openFile(self.io, path, .{
            .allow_directory = false,
            .follow_symlinks = false,
        }) catch return error.ReadFailed;
        defer file.close(self.io);
        const stat = file.stat(self.io) catch return error.ReadFailed;
        if (stat.kind != .file) return error.NotFile;
        if (stat.size > limit) return error.TooLarge;
        var buffer: [4096]u8 = undefined;
        var reader = file.reader(self.io, &buffer);
        const bytes = reader.interface.allocRemaining(self.allocator, .limited(limit)) catch |err|
            return switch (err) {
                error.StreamTooLong => error.TooLarge,
                error.OutOfMemory => error.OutOfMemory,
                error.ReadFailed => error.ReadFailed,
            };
        errdefer self.allocator.free(bytes);
        if (validate_utf8 and (!std.unicode.utf8ValidateSlice(bytes) or std.mem.indexOfScalar(u8, bytes, 0) != null))
            return error.InvalidUtf8;
        return bytes;
    }

    fn scanDir(
        self: *Model,
        builder: *Builder,
        dir: Dir,
        relative: []const u8,
        depth: u16,
        parent: u32,
        options: ScanOptions,
    ) Error!void {
        if (isCanceled(options)) return error.Canceled;
        if (depth >= @min(options.max_depth, 256)) return;
        var iterator = dir.iterate();
        while (true) {
            if (isCanceled(options)) return error.Canceled;
            const maybe = iterator.next(self.io) catch return error.ScanFailed;
            const entry = maybe orelse break;
            if (builder.visits_left == 0) return error.EntryLimitExceeded;
            builder.visits_left -= 1;
            if (!validComponent(entry.name) or isIgnored(self.ignore_names, entry.name)) continue;
            switch (entry.kind) {
                .directory => {
                    const child = openDirectory(self.io, dir, entry.name, true) catch continue;
                    defer child.close(self.io);
                    const path = try joinPath(self.allocator, relative, entry.name);
                    const index = try builder.addOwned(path, .directory, parent, depth + 1);
                    try self.scanDir(builder, child, path, depth + 1, index, options);
                },
                .file => {
                    const path = try joinPath(self.allocator, relative, entry.name);
                    _ = try builder.addOwned(path, .file, parent, depth + 1);
                },
                else => continue,
            }
        }
    }

    fn isIgnored(names: []const []const u8, name: []const u8) bool {
        if (std.mem.eql(u8, name, ".git") or std.mem.eql(u8, name, ".zig-cache") or
            std.mem.eql(u8, name, "zig-out") or std.mem.eql(u8, name, "node_modules")) return true;
        for (names) |ignored| if (std.mem.eql(u8, ignored, name)) return true;
        return false;
    }

    fn isCanceled(options: ScanOptions) bool {
        return options.cancel != null and options.cancel.?.load(.acquire);
    }
};

const Builder = struct {
    allocator: Allocator,
    entries: std.ArrayList(Entry) = .empty,
    max_entries: usize,
    visits_left: usize,
    path_bytes_left: usize,

    fn addOwned(
        self: *Builder,
        path: []u8,
        kind: Kind,
        parent: ?u32,
        depth: u16,
    ) Error!u32 {
        errdefer self.allocator.free(path);
        const index = self.entries.items.len;
        if (index >= self.max_entries or index >= std.math.maxInt(u32))
            return error.EntryLimitExceeded;
        if (path.len > self.path_bytes_left) return error.EntryLimitExceeded;
        self.path_bytes_left -= path.len;
        try self.entries.append(self.allocator, .{
            .id = path,
            .name = basename(path),
            .relative_path = path,
            .kind = kind,
            .parent = parent,
            .depth = depth,
        });
        return @intCast(index);
    }

    fn deinit(self: *Builder) void {
        for (self.entries.items) |entry| self.allocator.free(entry.relative_path);
        self.entries.deinit(self.allocator);
    }
};

fn lessEntry(_: void, left: Entry, right: Entry) bool {
    var a = std.mem.splitScalar(u8, left.relative_path, '/');
    var b = std.mem.splitScalar(u8, right.relative_path, '/');
    while (a.next()) |x| {
        const y = b.next() orelse return false;
        switch (std.mem.order(u8, x, y)) {
            .lt => return true,
            .gt => return false,
            .eq => {},
        }
    }
    return b.next() != null;
}

fn basename(path: []const u8) []const u8 {
    return if (std.mem.lastIndexOfScalar(u8, path, '/')) |slash| path[slash + 1 ..] else path;
}

fn joinPath(allocator: Allocator, parent: []const u8, name: []const u8) Error![]u8 {
    const extra = if (parent.len == 0) name.len else parent.len + 1 + name.len;
    const out = allocator.alloc(u8, extra) catch return error.OutOfMemory;
    if (parent.len == 0) @memcpy(out, name) else {
        @memcpy(out[0..parent.len], parent);
        out[parent.len] = '/';
        @memcpy(out[parent.len + 1 ..], name);
    }
    return out;
}

fn validateRelative(path: []const u8) Error!void {
    var it = std.mem.splitScalar(u8, path, '/');
    var depth: usize = 0;
    while (it.next()) |part| {
        depth += 1;
        if (depth > 256 or !validComponent(part)) return error.InvalidRelativePath;
    }
}

fn validComponent(part: []const u8) bool {
    if (part.len == 0 or !std.unicode.utf8ValidateSlice(part) or
        std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
    if (builtin.os.tag == .windows and (part[part.len - 1] == '.' or
        part[part.len - 1] == ' ' or std.mem.indexOfAny(u8, part, "\\:") != null)) return false;
    return std.mem.indexOfScalar(u8, part, 0) == null;
}

fn openDirectory(io: Io, parent: Dir, name: []const u8, iterate: bool) !Dir {
    const dir = try parent.openDir(io, name, .{ .iterate = iterate, .follow_symlinks = false });
    errdefer dir.close(io);
    if ((try dir.stat(io)).kind != .directory) return error.NotDir;
    return dir;
}

/// Background project I/O on the Windows workbench host.
pub const Worker = if (builtin.os.tag == .windows) @import("worker.zig").Worker else void;

test {
    _ = text_search;
    _ = editor_file;
    if (builtin.os.tag == .windows) _ = @import("worker.zig");
}

test "bounded no-follow scan and UTF-8 preview use an isolated root" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "ok.txt", .data = "hello" });
    try tmp.dir.createDirPath(std.testing.io, "src");
    try tmp.dir.createDirPath(std.testing.io, ".git");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/nested.txt", .data = "nested" });
    var abs: [Dir.max_path_bytes]u8 = undefined;
    const root_path = try tmp.dir.realPath(std.testing.io, &abs);
    var model = try Model.init(std.testing.allocator, std.testing.io, abs[0..root_path], .{});
    defer model.deinit();
    try std.testing.expectError(error.EntryLimitExceeded, model.scan(.{ .max_entries = 2 }));
    try std.testing.expectError(error.EntryLimitExceeded, model.scan(.{ .max_visited_entries = 0 }));
    try std.testing.expectError(error.EntryLimitExceeded, model.scan(.{ .max_path_bytes = 0 }));
    var snapshot = try model.scan(.{ .max_depth = 1, .max_entries = 8 });
    defer snapshot.deinit();
    try std.testing.expectEqual(@as(usize, 3), snapshot.items().len);
    const preview = try model.readPreview("ok.txt", 10);
    defer std.testing.allocator.free(preview);
    try std.testing.expectEqualStrings("hello", preview);
    try std.testing.expectError(error.InvalidRelativePath, model.readPreview("../ok.txt", 10));
    try std.testing.expectError(error.TooLarge, model.readPreview("ok.txt", 4));
    try std.testing.expectError(error.NotFile, model.readPreview(".git/config", 10));
    if (builtin.os.tag == .windows) {
        try std.testing.expectError(error.InvalidRelativePath, model.readPreview("..\\ok.txt", 10));
        try std.testing.expectError(error.InvalidRelativePath, model.readPreview("ok.txt:ads", 10));
    }
}
