//! Read-only Git baseline lookup and bounded line markers. No process, hooks, filters, or network.
const std = @import("std");
const editor_file = @import("../editor_file.zig");
const history_reader = @import("history/history.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;
const Oid = [20]u8;

pub const max_file_bytes = 16 * 1024 * 1024;
pub const max_object_bytes = 16 * 1024 * 1024;
pub const max_mark_lines = 4096;

pub const Mark = @import("autocode_project_contract").GitMark;
pub const Kind = Mark.Kind;

pub const Error = error{ Unsupported, Invalid, TooLarge, ReadFailed } || Allocator.Error;
pub const PackCache = @import("pack.zig").Cache;
const Cancel = ?*const std.atomic.Value(bool);

/// Computes the working-tree versus HEAD markers for one normalized relative path.
/// Unsupported repository layouts fail closed as `error.Unsupported`.
pub fn marks(allocator: Allocator, io: Io, root_path: []const u8, relative: []const u8, current: []const u8) Error![]Mark {
    if (current.len > editor_file.max_bytes) return error.TooLarge;
    var root = Dir.cwd().openDir(io, root_path, .{ .iterate = false, .follow_symlinks = false }) catch return error.Unsupported;
    defer root.close(io);
    const git = history_reader.openRepo(io, root) catch |err| switch (err) {
        error.NotRepository => return error.Unsupported,
        else => |failure| return failure,
    };
    defer git.close(io);
    const head = try headOid(allocator, io, git);
    const baseline = history_reader.readCommitFile(
        allocator,
        io,
        git,
        head,
        relative,
        null,
    ) catch |err| switch (err) {
        error.Canceled => unreachable,
        else => |failure| return failure,
    };
    defer if (baseline) |bytes| allocator.free(bytes);
    return diff(allocator, if (baseline) |bytes| bytes else "", current);
}

fn empty(allocator: Allocator) Error![]Mark {
    return allocator.alloc(Mark, 0);
}

pub fn validRef(path: []const u8) bool {
    if (path.len < 6 or path.len > 256 or !std.mem.startsWith(u8, path, "refs/") or
        std.mem.indexOf(u8, path, "..") != null or !editor_file.validRelative(path)) return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part[0] == '.' or std.mem.endsWith(u8, part, ".lock") or std.mem.indexOf(u8, part, "@{") != null) return false;
        for (part) |ch| if (ch <= 0x20 or ch == 0x7f or std.mem.indexOfScalar(u8, "~^:?*[\\<>\"|", ch) != null) return false;
    }
    return true;
}

pub fn validHeadOid(bytes: []const u8) ?Oid {
    if (bytes.len != 40) return null;
    for (bytes) |ch| if (!std.ascii.isHex(ch)) return null;
    const oid = parseHexOid(bytes) orelse return null;
    return if (std.mem.allEqual(u8, &oid, 0)) null else oid;
}

/// Display-only HEAD, including packed and unborn branches. Do not resolve the ref.
pub const Branch = struct {
    data: [256]u8 = undefined,
    len: usize = 0,

    pub fn name(self: *const Branch) ?[]const u8 {
        return if (self.len == 0) null else self.data[0..self.len];
    }
};

pub fn branch(allocator: Allocator, io: Io, root: Dir) Branch {
    const git = root.openDir(io, ".git", .{ .follow_symlinks = false }) catch return .{};
    defer git.close(io);
    const text = readBounded(allocator, io, git, "HEAD", 256) catch return .{};
    defer allocator.free(text);
    const line = std.mem.trim(u8, text, " \t\r\n");
    const prefix = "ref: refs/heads/";
    const label = if (std.mem.startsWith(u8, line, prefix) and validRef(line[5..]) and line.len > prefix.len)
        line[prefix.len..]
    else if (validHeadOid(line) != null) line[0..7] else return .{};
    if (!std.unicode.utf8ValidateSlice(label)) return .{};
    var result: Branch = .{ .len = label.len };
    @memcpy(result.data[0..label.len], label);
    return result;
}

pub fn readBounded(allocator: Allocator, io: Io, dir: Dir, path: []const u8, limit: usize) Error![]u8 {
    const before = dir.statFile(io, path, .{ .follow_symlinks = false }) catch return error.ReadFailed;
    if (before.kind != .file) return error.ReadFailed;
    const file = dir.openFile(io, path, .{ .allow_directory = false, .follow_symlinks = false }) catch return error.ReadFailed;
    defer file.close(io);
    const stat = file.stat(io) catch return error.ReadFailed;
    if (stat.kind != .file) return error.ReadFailed;
    if (stat.size > limit) return error.TooLarge;
    var buffer: [4096]u8 = undefined;
    var reader = file.reader(io, &buffer);
    return reader.interface.allocRemaining(allocator, .limited(limit)) catch |err| switch (err) {
        error.StreamTooLong => error.TooLarge,
        error.OutOfMemory => error.OutOfMemory,
        else => error.ReadFailed,
    };
}

fn parseHexOid(bytes: []const u8) ?Oid {
    if (bytes.len < 40) return null;
    var out: Oid = undefined;
    for (0..20) |i| out[i] = std.fmt.parseInt(u8, bytes[i * 2 .. i * 2 + 2], 16) catch return null;
    return out;
}

fn headOid(allocator: Allocator, io: Io, git: Dir) Error!Oid {
    return (readHead(allocator, io, git, null) catch |err| switch (err) {
        error.Canceled => unreachable,
        else => |failure| return failure,
    }) orelse error.Unsupported;
}

/// Only a direct on-disk HEAD or an in-directory loose/packed branch ref is used.
pub fn readHead(allocator: Allocator, io: Io, git: Dir, cancel: ?*const std.atomic.Value(bool)) (Error || error{Canceled})!?Oid {
    const text = try readBounded(allocator, io, git, "HEAD", 256);
    defer allocator.free(text);
    return resolveHead(allocator, io, git, text, cancel);
}

pub fn resolveHead(allocator: Allocator, io: Io, git: Dir, text: []const u8, cancel: ?*const std.atomic.Value(bool)) (Error || error{Canceled})!?Oid {
    const line = std.mem.trim(u8, text, " \t\r\n");
    if (!std.mem.startsWith(u8, line, "ref: ")) return @as(?Oid, validHeadOid(line) orelse return error.Unsupported);
    const ref = line[5..];
    if (!std.mem.startsWith(u8, ref, "refs/heads/")) return error.Unsupported;
    return resolveRef(allocator, io, git, ref, cancel);
}

/// Resolves one direct ref with loose-over-packed precedence. Never follows symrefs.
pub fn resolveRef(allocator: Allocator, io: Io, git: Dir, ref: []const u8, cancel: ?*const std.atomic.Value(bool)) (Error || error{Canceled})!?Oid {
    if (cancel) |flag| if (flag.load(.acquire)) return error.Canceled;
    if (try readRefText(allocator, io, git, ref)) |text| {
        defer allocator.free(text);
        return @as(?Oid, validHeadOid(std.mem.trim(u8, text, " \t\r\n")) orelse return error.Unsupported);
    }
    const packed_refs = try readOptional(allocator, io, git, "packed-refs", 2 * 1024 * 1024) orelse return null;
    defer allocator.free(packed_refs);
    var oid: ?Oid = null;
    var lines = std.mem.splitScalar(u8, packed_refs, '\n');
    while (lines.next()) |raw| {
        if (cancel) |flag| if (flag.load(.acquire)) return error.Canceled;
        if (raw.len == 0 or raw[0] == '#' or raw[0] == '^') continue;
        const space = std.mem.indexOfScalar(u8, raw, ' ') orelse return error.Invalid;
        if (std.mem.eql(u8, std.mem.trimEnd(u8, raw[space + 1 ..], "\r"), ref)) {
            if (oid != null) return error.Invalid;
            oid = validHeadOid(raw[0..space]) orelse return error.Invalid;
        }
    }
    return oid;
}

pub fn readRefText(allocator: Allocator, io: Io, git: Dir, ref: []const u8) Error!?[]u8 {
    if (!validRef(ref)) return error.Unsupported;
    const Directory = @import("../links.zig").Directory;
    var dir = git;
    var owned = false;
    defer if (owned) dir.close(io);
    var parts = std.mem.splitScalar(u8, ref, '/');
    while (parts.next()) |part| {
        if (parts.peek() == null) return readOptional(allocator, io, dir, part, 264);
        const next = (Directory.open(io, dir, part, false) catch |err|
            return if (err == error.FileNotFound) null else error.Unsupported).dir;
        if (owned) dir.close(io);
        dir = next;
        owned = true;
    }
    unreachable;
}

pub fn readOptional(allocator: Allocator, io: Io, dir: Dir, name: []const u8, limit: usize) Error!?[]u8 {
    const stat = dir.statFile(io, name, .{ .follow_symlinks = false }) catch |err|
        return if (err == error.FileNotFound) null else error.ReadFailed;
    if (stat.kind != .file) return error.Unsupported;
    return try readBounded(allocator, io, dir, name, limit);
}

pub fn looseObject(allocator: Allocator, io: Io, git: Dir, oid: Oid, limit: usize) Error![]u8 {
    return (try readLooseOptional(allocator, io, git, oid, limit)) orelse error.Unsupported;
}

pub fn readLooseOptional(allocator: Allocator, io: Io, git: Dir, oid: Oid, limit: usize) Error!?[]u8 {
    const hex = std.fmt.bytesToHex(oid, .lower);
    const limit_bounded = @min(limit, max_object_bytes);
    const Directory = @import("../links.zig").Directory;
    const objects = (Directory.open(io, git, "objects", false) catch return error.Unsupported).dir;
    defer objects.close(io);
    const sub = (Directory.open(io, objects, hex[0..2], false) catch |err|
        return if (err == error.FileNotFound) null else error.Unsupported).dir;
    defer sub.close(io);
    const compressed = (try readOptional(allocator, io, sub, hex[2..], limit_bounded + 4096)) orelse return null;
    defer allocator.free(compressed);
    var input = Io.Reader.fixed(compressed);
    var inflate_buf: [std.compress.flate.max_window_len]u8 = undefined;
    var inflate: std.compress.flate.Decompress = .init(&input, .zlib, &inflate_buf);
    return inflate.reader.allocRemaining(allocator, .limited(limit_bounded)) catch |err| switch (err) {
        error.StreamTooLong => error.TooLarge,
        error.OutOfMemory => error.OutOfMemory,
        else => error.Invalid,
    };
}

/// Checks the canonical object's type, declared size, and identity, regardless of storage.
pub fn readTypedObject(allocator: Allocator, io: Io, git: Dir, oid: Oid, kind: []const u8, limit: usize) Error![]u8 {
    var cache: PackCache = .{};
    defer cache.deinit(allocator, io);
    return readTypedObjectCached(allocator, io, git, oid, kind, limit, &cache, null) catch |err| switch (err) {
        error.Canceled => unreachable,
        else => |failure| return failure,
    };
}

pub fn readTypedObjectCached(allocator: Allocator, io: Io, git: Dir, oid: Oid, kind: []const u8, limit: usize, cache: *PackCache, cancel: Cancel) (Error || error{Canceled})![]u8 {
    if (cancel) |flag| if (flag.load(.acquire)) return error.Canceled;
    const raw = (try readLooseOptional(allocator, io, git, oid, limit)) orelse
        try cache.read(allocator, io, git, oid, @min(limit, max_object_bytes), cancel);
    errdefer allocator.free(raw);
    if (cancel) |flag| if (flag.load(.acquire)) return error.Canceled;
    const end = std.mem.indexOfScalar(u8, raw, 0) orelse return error.Invalid;
    if (end <= kind.len + 1 or !std.mem.startsWith(u8, raw, kind) or raw[kind.len] != ' ') return error.Invalid;
    const length = raw[kind.len + 1 .. end];
    for (length) |ch| if (!std.ascii.isDigit(ch)) return error.Invalid;
    const size = std.fmt.parseInt(usize, length, 10) catch return error.Invalid;
    if (size != raw.len - end - 1) return error.Invalid;
    var actual: Oid = undefined;
    std.crypto.hash.Sha1.hash(raw, &actual, .{});
    if (!std.mem.eql(u8, &actual, &oid)) return error.Invalid;
    return raw;
}

pub fn commitTree(body: []const u8) Error!Oid {
    if (body.len < 46 or !std.mem.startsWith(u8, body, "tree ") or body[45] != '\n') return error.Invalid;
    return validHeadOid(body[5..45]) orelse error.Invalid;
}

fn lineCount(bytes: []const u8) usize {
    return 1 + std.mem.count(u8, bytes, "\n");
}

fn diff(allocator: Allocator, old: []const u8, current: []const u8) Error![]Mark {
    const new_count = lineCount(current);
    var prefix: usize = 0;
    while (prefix < old.len and prefix < current.len and old[prefix] == current[prefix]) : (prefix += 1) {}
    var suffix: usize = 0;
    while (suffix < old.len -| prefix and suffix < current.len -| prefix and old[old.len - 1 - suffix] == current[current.len - 1 - suffix]) : (suffix += 1) {}
    if (prefix == old.len and prefix == current.len) return empty(allocator);
    const new_start = std.mem.count(u8, current[0..prefix], "\n");
    const new_end = new_start + std.mem.count(u8, current[prefix .. current.len - suffix], "\n");
    const kind: Kind = if (old.len -| prefix - suffix == 0) .added else if (current.len -| prefix - suffix == 0) .deleted else .modified;
    const first = if (new_end > new_start) new_start else @min(new_start, new_count -| 1);
    const count = if (new_end > new_start) new_end - new_start else 1;
    const n = @min(count, max_mark_lines);
    const out = try allocator.alloc(Mark, n);
    for (out, 0..) |*mark, i| mark.* = .{ .line = first + i, .kind = kind };
    return out;
}

test "git diff marks classify added and deleted lines" {
    const t = std.testing;
    const added = try diff(t.allocator, "one\n", "one\ntwo\n");
    defer t.allocator.free(added);
    try t.expect(added.len > 0 and added[0].kind == .added);
    const deleted = try diff(t.allocator, "one\ntwo\n", "one\n");
    defer t.allocator.free(deleted);
    try t.expect(deleted.len > 0 and deleted[0].kind == .deleted);
}

pub fn payload(raw: []const u8) []const u8 {
    return raw[std.mem.indexOfScalar(u8, raw, 0).? + 1 ..];
}

pub fn matchesBlob(bytes: []const u8, wanted: Oid) bool {
    return std.mem.eql(u8, &blobOid(bytes), &wanted);
}

pub fn blobOid(bytes: []const u8) Oid {
    const Sha = std.crypto.hash.Sha1;
    var hash: Sha = .init(.{});
    var header: [32]u8 = undefined;
    hash.update(std.fmt.bufPrint(&header, "blob {d}\x00", .{bytes.len}) catch unreachable);
    hash.update(bytes);
    var digest: Oid = undefined;
    hash.final(&digest);
    return digest;
}

pub fn textLines(bytes: []const u8) ?usize {
    if (std.mem.indexOfScalar(u8, bytes, 0) != null or !std.unicode.utf8ValidateSlice(bytes)) return null;
    return std.mem.count(u8, bytes, "\n") + @intFromBool(bytes.len != 0 and bytes[bytes.len - 1] != '\n');
}

// A one-line replacement is exact; omit stats for arbitrary multi-hunk diffs.
pub fn lineStats(old: []const u8, new: []const u8) ?@import("autocode_project_contract").GitChange.Stats {
    const a = textLines(old) orelse return null;
    const b = textLines(new) orelse return null;
    if (std.mem.eql(u8, old, new)) return .{ .added = 0, .deleted = 0 };
    if (a == 0 or b == 0 or (a == 1 and b == 1)) return .{ .added = b, .deleted = a };
    return null;
}

test "Git panel reads index, HEAD, untracked and filter policy without a Git process" {
    const t = std.testing;
    const project = @import("../root.zig");
    const panel = @import("panel.zig");
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var absolute: [Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(t.io, &absolute);
    var model = try project.Model.init(t.allocator, t.io, absolute[0..len], .{});
    defer model.deinit();
    var cancel: std.atomic.Value(bool) = .init(false);
    try t.expect((try panel.scan(&model, &cancel)) == .not_repository);
    const old = try fixtureObject(tmp.dir, "blob 4\x00old\n");
    const staged = try fixtureObject(tmp.dir, "blob 7\x00staged\n");
    var buffer: [128]u8 = undefined;
    const tree = try fixtureObject(tmp.dir, try std.fmt.bufPrint(&buffer, "tree 72\x00100644 gone.txt\x00{s}100644 work.txt\x00{s}", .{ &old, &old }));
    const tree_hex = std.fmt.bytesToHex(tree, .lower);
    const commit = try fixtureObject(tmp.dir, try std.fmt.bufPrint(&buffer, "commit 46\x00tree {s}\n", .{&tree_hex}));
    const commit_hex = std.fmt.bytesToHex(commit, .lower);
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".git/HEAD", .data = "ref: refs/heads/main\n" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".git/packed-refs", .data = try std.fmt.bufPrint(&buffer, "{s} refs/heads/main\n", .{&commit_hex}) });
    var index: [12 + 72 + 20]u8 = @splat(0);
    @memcpy(index[0..4], "DIRC");
    std.mem.writeInt(u32, index[4..8], 2, .big);
    std.mem.writeInt(u32, index[8..12], 1, .big);
    std.mem.writeInt(u32, index[36..40], 0o100644, .big);
    @memcpy(index[52..72], &staged);
    std.mem.writeInt(u16, index[72..74], 8, .big);
    @memcpy(index[74..82], "work.txt");
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".git/index", .data = &index });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "work.txt", .data = "edited\n" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "new.txt", .data = "public\n" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "ignored.tmp", .data = "ignored" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "private.txt", .data = "private" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".gitignore", .data = "*.tmp\n.gitignore\n" });
    try model.configure(.{ .protected = &.{"private.txt"} });
    var result = try panel.scan(&model, &cancel);
    defer result.deinit();
    try t.expect(result == .ready);
    try t.expect(!result.ready.limited);
    try t.expectEqual(@as(usize, 3), result.ready.changes.len);
    const Change = @import("autocode_project_contract").GitChange;
    const rows = result.ready.changes;
    try t.expectEqualStrings("work.txt", rows[0].path);
    try t.expectEqual(Change.Status.modified, rows[0].staged.?);
    try t.expectEqual(Change.Status.modified, rows[0].worktree.?);
    try t.expectEqual(Change.Stats{ .added = 1, .deleted = 1 }, rows[0].worktree_stats.?);
    try t.expectEqualStrings("old\n", rows[0].staged_diff.?.before);
    try t.expectEqualStrings("staged\n", rows[0].worktree_diff.?.before);
    try t.expectEqualStrings("edited\n", rows[0].worktree_diff.?.after);
    try t.expectEqualStrings("gone.txt", rows[1].path);
    try t.expectEqual(Change.Status.deleted, rows[1].staged.?);
    try t.expect(!rows[1].openable);
    try t.expectEqualStrings("", rows[1].staged_diff.?.after);
    try t.expectEqualStrings("new.txt", rows[2].path);
    try t.expectEqual(Change.Status.untracked, rows[2].worktree.?);
    cancel.store(true, .release);
    try t.expectError(error.Canceled, panel.scan(&model, &cancel));
}

pub fn fixtureObject(dir: Dir, raw: []const u8) !Oid {
    const t = std.testing;
    var id: Oid = undefined;
    std.crypto.hash.Sha1.hash(raw, &id, .{});
    const hex = std.fmt.bytesToHex(id, .lower);
    var path_buf: [64]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, ".git/objects/{s}/{s}", .{ hex[0..2], hex[2..] });
    try dir.createDirPath(t.io, path[0 .. ".git/objects/".len + 2]);
    var out: Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    var buffer: [256]u8 = undefined;
    var zlib = try std.compress.flate.Compress.Raw.init(&out.writer, &buffer, .zlib);
    try zlib.writer.writeAll(raw);
    try zlib.finish();
    try dir.writeFile(t.io, .{ .sub_path = path, .data = out.written() });
    return id;
}
