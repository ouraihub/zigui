//! Explicit-root, read-only workspace filesystem model.
//! Model owns the root handle and allocator-backed path copy. Snapshots own every byte they expose;
//! callers may read them concurrently after scan returns, but must not mutate or use after deinit.
const std = @import("std");
const builtin = @import("builtin");
const contract = @import("autocode_project_contract");
const text_search = @import("search.zig");
const patterns = @import("autocode_project_patterns");
const links = @import("links.zig");
const Directory = links.Directory;

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;
const File = Io.File;

pub const Error = error{
    InvalidRoot,
    InvalidRelativePath,
    InvalidUtf8,
    InvalidRegex,
    FileNotFound,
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
pub const SearchSeed = contract.SearchSeed;
pub const max_search_query = contract.max_search_query;
pub const git = @import("git/repository.zig");
pub const git_history = @import("git/history/history.zig");
pub const git_remote_config = @import("git/remote_config.zig");
pub const git_worktrees = @import("git/worktrees.zig");
pub const git_write = @import("git/write/transaction.zig");
pub const editor_file = @import("editor_file.zig");
pub const privatePath = @import("privacy.zig").private;

pub const ScanPolicy = struct {
    exclusions: []const []const u8 = &.{},
    inclusions: []const []const u8 = &.{},
    depth: u16 = 0,
    symlinks: enum { expanded, always } = .expanded,
    /// Null disables filtering; a non-null empty list still validates names.
    protected: ?[]const []const u8 = null,
    git_enabled: bool = true,
    git_diff: bool = true,
    git_status: bool = true,
    git_default_branch: bool = false,

    pub fn clone(self: ScanPolicy, allocator: Allocator) Allocator.Error!Owned {
        var arena: std.heap.ArenaAllocator = .init(allocator);
        errdefer arena.deinit();
        var value = self;
        value.exclusions = try copyStrings(arena.allocator(), self.exclusions);
        value.inclusions = try copyStrings(arena.allocator(), self.inclusions);
        if (self.protected) |names| value.protected = try copyStrings(arena.allocator(), names);
        return .{ .arena = arena, .value = value };
    }

    pub const Owned = struct {
        arena: std.heap.ArenaAllocator,
        value: ScanPolicy,

        pub fn deinit(self: *Owned) void {
            self.arena.deinit();
        }
    };
};

fn copyStrings(allocator: Allocator, input: []const []const u8) Allocator.Error![]const []const u8 {
    const out = try allocator.alloc([]const u8, input.len);
    for (out, input) |*dest, src| dest.* = try allocator.dupe(u8, src);
    return out;
}

/// Limits a scan. `cancel` is an optional atomic flag owned by the worker; it is borrowed only
/// for the duration of `scan` and lets superseded work stop without touching UI state.
pub const ScanOptions = struct {
    max_depth: u16 = 32,
    max_entries: usize = 20_000,
    /// Counts even ignored directory entries, allowing callers to bound enumeration work.
    max_visited_entries: usize = std.math.maxInt(usize),
    /// Total bytes of retained relative paths, not counting the entry structs.
    max_path_bytes: usize = std.math.maxInt(usize),
    /// A bounded all-files request bypasses the eager depth and ignored-directory limits.
    /// It still honors exclusions and the configured symlink policy.
    complete: bool = false,
    cancel: ?*const std.atomic.Value(bool) = null,
    /// Called between batches of visited entries, including filtered rows.
    /// The callback may read the model without changing its policy or expansions.
    between_batches: ?BatchCallback = null,

    pub const BatchCallback = struct {
        context: *anyopaque,
        run: *const fn (*anyopaque, *Model) void,
    };
};

/// Owned, immutable scan result. Entry slices and their backing paths remain valid until deinit.
pub const Snapshot = struct {
    allocator: Allocator,
    entries: []Entry,
    /// Bounded ignored rows or ignore rule bytes were omitted.
    limited: bool = false,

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
    ignore_storage: std.heap.ArenaAllocator,
    resolver: links.Resolver,
    policy: ?ScanPolicy.Owned = null,
    expanded: std.StringHashMapUnmanaged(void) = .empty,

    pub const InitOptions = struct {
        /// Additional basename entries to omit. Built-ins are always omitted.
        ignore_names: []const []const u8 = &.{},
    };

    /// Opens the selected root without following its final component, and owns its settings.
    pub fn init(allocator: Allocator, io: Io, root_path: []const u8, options: InitOptions) Error!Model {
        if (!Dir.path.isAbsolute(root_path) or std.mem.indexOfScalar(u8, root_path, 0) != null)
            return error.InvalidRoot;
        if (!std.unicode.utf8ValidateSlice(root_path)) return error.InvalidUtf8;
        const root = Directory.open(io, .cwd(), root_path, true) catch return error.InvalidRoot;
        errdefer root.dir.close(io);
        var buffer: [Dir.max_path_bytes]u8 = undefined;
        const canonical = if (root.dir.realPath(io, &buffer)) |n| buffer[0..n] else |_| root_path;
        const owned = try allocator.dupe(u8, canonical);
        errdefer allocator.free(owned);
        var ignore_storage: std.heap.ArenaAllocator = .init(allocator);
        errdefer ignore_storage.deinit();
        const names = try copyStrings(ignore_storage.allocator(), options.ignore_names);
        return .{
            .allocator = allocator,
            .io = io,
            .root_path = owned,
            .root = root.dir,
            .ignore_names = names,
            .ignore_storage = ignore_storage,
            .resolver = .{ .allocator = allocator, .io = io, .root = root.dir, .absolute = owned, .root_inode = root.inode },
        };
    }

    pub fn deinit(self: *Model) void {
        if (self.policy) |*policy| policy.deinit();
        var keys = self.expanded.keyIterator();
        while (keys.next()) |key| self.allocator.free(key.*);
        self.expanded.deinit(self.allocator);
        self.ignore_storage.deinit();
        self.root.close(self.io);
        self.allocator.free(self.root_path);
        self.* = undefined;
    }

    pub fn configure(self: *Model, options: ScanPolicy) Allocator.Error!void {
        self.adoptPolicy(try options.clone(self.allocator));
    }

    pub fn adoptPolicy(self: *Model, policy: ScanPolicy.Owned) void {
        if (self.policy) |*old| old.deinit();
        self.policy = policy;
    }

    pub fn adoptExpansions(self: *Model, paths: *std.StringHashMapUnmanaged(void)) Allocator.Error!void {
        try self.expanded.ensureUnusedCapacity(self.allocator, paths.count());
        var keys = paths.keyIterator();
        while (keys.next()) |key| {
            const entry = self.expanded.getOrPutAssumeCapacity(key.*);
            if (entry.found_existing) self.allocator.free(key.*);
        }
        paths.clearRetainingCapacity();
    }

    pub fn expand(self: *Model, path: []const u8) Error!void {
        try validateRelative(path);
        if (self.expanded.contains(path)) return;
        const owned = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(owned);
        try self.expanded.put(self.allocator, owned, {});
    }

    pub fn scanPolicy(self: *const Model) ScanPolicy {
        return if (self.policy) |policy| policy.value else .{};
    }

    /// The eager scan and on-demand expansion always remain within the hard snapshot limits.
    pub fn scan(self: *Model, options: ScanOptions) Error!Snapshot {
        return @import("scanner.zig").run(self, options);
    }

    /// Reads a bounded UTF-8 file. Directory aliases are resolved and then reopened below
    /// the selected root without following reparse points; file symlinks are never read.
    pub fn readPreview(self: *Model, relative_path: []const u8, max_bytes: usize) Error![]u8 {
        return (try self.readCheckedPreview(relative_path, max_bytes, true)).bytes;
    }

    /// Like `readPreview`, but without interpreting the file's contents.
    pub fn readBinaryPreview(self: *Model, relative_path: []const u8, max_bytes: usize) Error![]u8 {
        return (try self.readCheckedPreview(relative_path, max_bytes, false)).bytes;
    }

    pub const CheckedPreview = struct { bytes: []u8, linked: bool };

    pub fn readCheckedPreview(self: *Model, path: []const u8, limit: usize, utf8: bool) Error!CheckedPreview {
        try validateRelative(path);
        if (self.excluded(path) or self.protected(path)) return error.NotFile;
        var linked = false;
        const bytes = try self.previewAt(self.root, "", path, limit, utf8, &.{ .inode = self.resolver.root_inode }, &linked);
        return .{ .bytes = bytes, .linked = linked };
    }

    /// Finds one case-insensitive literal match per line in checked UTF-8 text. The caller
    /// owns the result; `cancel` is borrowed only for the duration of the search.
    pub fn search(self: *Model, query: []const u8, cancel: ?*const std.atomic.Value(bool)) Error!SearchResult {
        return text_search.find(self, query, cancel);
    }

    fn previewAt(self: *Model, dir: Dir, physical: []const u8, path: []const u8, limit: usize, validate_utf8: bool, ancestors: *const Ancestor, linked: *bool) Error![]u8 {
        if (std.mem.indexOfScalar(u8, path, '/')) |end| {
            const name = path[0..end];
            if (isHardExcluded(self.ignore_names, name)) return error.NotFile;
            const stat = dir.statFile(self.io, name, .{ .follow_symlinks = false }) catch |err| return previewError(err);
            const branch: links.Resolver.Resolved = if (stat.kind == .sym_link) branch: {
                if (self.policy == null) return error.NotFile;
                linked.* = true;
                break :branch self.resolver.link(dir, physical, name, false) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return error.ReadFailed, // A broken or rejected alias is not proof of deletion.
                };
            } else branch: {
                if (stat.kind != .directory) return error.NotFile;
                const child_path = try links.append(self.allocator, physical, name);
                errdefer self.allocator.free(child_path);
                break :branch .{
                    .directory = Directory.open(self.io, dir, name, false) catch |err| return previewError(err),
                    .physical = child_path,
                };
            };
            defer branch.directory.dir.close(self.io);
            defer self.allocator.free(branch.physical);
            if (ancestors.contains(branch.directory.inode) or self.excluded(branch.physical) or self.protected(branch.physical)) return error.NotFile;
            return self.previewAt(branch.directory.dir, branch.physical, path[end + 1 ..], limit, validate_utf8, &.{
                .inode = branch.directory.inode,
                .parent = ancestors,
            }, linked);
        }
        const file_path = try links.append(self.allocator, physical, path);
        defer self.allocator.free(file_path);
        if (linked.* and (self.excluded(file_path) or self.protected(file_path))) return error.NotFile;
        return self.readRegular(dir, path, limit, validate_utf8);
    }

    pub fn readRegular(self: *Model, dir: Dir, name: []const u8, limit: usize, validate_utf8: bool) Error![]u8 {
        if (!links.validComponent(name)) return error.InvalidRelativePath;
        const before = dir.statFile(self.io, name, .{ .follow_symlinks = false }) catch |err| return previewError(err);
        if (before.kind != .file) return error.NotFile;
        const file = dir.openFile(self.io, name, .{
            .allow_directory = false,
            .follow_symlinks = false,
        }) catch |err| return previewError(err);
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

    pub fn excluded(self: *const Model, path: []const u8) bool {
        if (path.len == 0) return false;
        var parts = std.mem.splitScalar(u8, path, '/');
        while (parts.next()) |part| {
            if (isHardExcluded(self.ignore_names, part)) return true;
            const end = @intFromPtr(part.ptr) - @intFromPtr(path.ptr) + part.len;
            if (patterns.any(self.scanPolicy().exclusions, path[0..end])) return true;
        }
        return false;
    }

    pub fn protected(self: *const Model, path: []const u8) bool {
        const configured = self.scanPolicy().protected orelse return false;
        if (path.len == 0) return false;
        var end = path.len;
        while (end != 0) {
            if (privatePath(configured, path[0..end])) return true;
            end = std.mem.lastIndexOfScalar(u8, path[0..end], '/') orelse 0;
        }
        return false;
    }

    pub fn isHardExcluded(names: []const []const u8, name: []const u8) bool {
        for ([_][]const u8{ ".git", ".zig-cache", ".zigui-trash", "zig-out", "node_modules" }) |ignored|
            if (links.equalName(name, ignored)) return true;
        for (names) |ignored| if (links.equalName(name, ignored)) return true;
        return false;
    }
};

fn previewError(err: anyerror) Error {
    return if (err == error.FileNotFound) error.FileNotFound else error.ReadFailed;
}

pub const Ancestor = struct {
    inode: File.INode,
    parent: ?*const Ancestor = null,

    pub fn contains(self: *const Ancestor, inode: File.INode) bool {
        var node: ?*const Ancestor = self;
        while (node) |n| : (node = n.parent) if (n.inode == inode) return true;
        return false;
    }
};

pub fn validateRelative(path: []const u8) Error!void {
    var it = std.mem.splitScalar(u8, path, '/');
    var depth: usize = 0;
    while (it.next()) |part| {
        depth += 1;
        if (depth > links.max_depth or !links.validComponent(part)) return error.InvalidRelativePath;
    }
}

pub const ScanOperation = @import("scan_operation.zig").ScanOperation;
pub const ScanResult = @import("scan_operation.zig").ScanResult;

/// Background project I/O on the Windows workbench host.
pub const Worker = if (builtin.os.tag == .windows) @import("worker/worker.zig").Worker else void;
/// Owned results returned by Worker.take; release after projecting them onto the UI.
pub const WorkerUpdate = @import("worker/update.zig").Update;

test {
    _ = text_search;
    _ = editor_file;
    _ = git_write;
    _ = git_history;
    _ = git_worktrees;
    _ = @import("privacy.zig");
    _ = @import("scan_test.zig");
    if (builtin.os.tag == .windows) _ = @import("worker/worker.zig");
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
    try std.testing.expectError(error.FileNotFound, model.readPreview("src/missing", 10));
    try std.testing.expectError(error.FileNotFound, model.readPreview("missing/file", 10));
    try std.testing.expectError(error.NotFile, model.readPreview("src", 10));
    if (builtin.os.tag == .windows) {
        try std.testing.expectError(error.InvalidRelativePath, model.readPreview("..\\ok.txt", 10));
        try std.testing.expectError(error.InvalidRelativePath, model.readPreview("ok.txt:ads", 10));
    }
}
