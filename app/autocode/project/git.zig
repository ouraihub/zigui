//! Read-only Git baseline lookup and bounded line markers. No process, hooks, filters, or network.
// Direct loose-object reads only; packed repositories fail closed.
const std = @import("std");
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

/// Computes the working-tree versus HEAD markers for one normalized relative path.
/// Unsupported repository layouts fail closed as `error.Unsupported`.
pub fn marks(allocator: Allocator, io: Io, root_path: []const u8, relative: []const u8, current: []const u8) Error![]Mark {
    if (!validRelative(relative) or current.len > max_file_bytes) return error.Unsupported;
    var root = Dir.cwd().openDir(io, root_path, .{ .iterate = false, .follow_symlinks = false }) catch return error.Unsupported;
    defer root.close(io);
    var git = root.openDir(io, ".git", .{ .iterate = false, .follow_symlinks = false }) catch return error.Unsupported;
    defer git.close(io);
    const head = try headOid(allocator, io, git);
    const baseline = treeFile(allocator, io, git, head, relative) catch |err| switch (err) {
        error.Unsupported, error.Invalid, error.ReadFailed => return empty(allocator),
        error.OutOfMemory => return error.OutOfMemory,
        error.TooLarge => return error.TooLarge,
    };
    defer if (baseline) |bytes| allocator.free(bytes);
    return diff(allocator, if (baseline) |bytes| bytes else "", current);
}

fn empty(allocator: Allocator) Error![]Mark {
    return allocator.alloc(Mark, 0);
}

fn validRelative(path: []const u8) bool {
    if (path.len == 0 or path.len > 4096 or !std.unicode.utf8ValidateSlice(path)) return false;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |part| if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..") or
        std.mem.indexOfAny(u8, part, "\\:") != null or std.mem.indexOfScalar(u8, part, 0) != null) return false;
    return true;
}

fn validRef(path: []const u8) bool {
    if (path.len < 6 or path.len > 256 or !std.mem.startsWith(u8, path, "refs/")) return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..") or
            part[part.len - 1] == '.' or std.mem.indexOf(u8, part, "@{") != null) return false;
        for (part) |ch| if (ch < 0x20 or ch == 0x7f or std.mem.indexOfScalar(u8, "~^:?*[\\", ch) != null) return false;
    }
    return true;
}

fn validHeadOid(bytes: []const u8) ?Oid {
    return if (bytes.len == 40) parseHexOid(bytes) else null;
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

fn readBounded(allocator: Allocator, io: Io, dir: Dir, path: []const u8, limit: usize) Error![]u8 {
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
    const text = try readBounded(allocator, io, git, "HEAD", 256);
    defer allocator.free(text);
    const line = std.mem.trim(u8, text, " \t\r\n");
    if (std.mem.startsWith(u8, line, "ref: ")) {
        const ref = line[6..];
        if (!validRef(ref)) return error.Unsupported;
        const value = try readBounded(allocator, io, git, ref, 128);
        defer allocator.free(value);
        return validHeadOid(std.mem.trim(u8, value, " \t\r\n")) orelse error.Invalid;
    }
    return validHeadOid(line) orelse error.Invalid;
}

fn object(allocator: Allocator, io: Io, git: Dir, oid: Oid) Error![]u8 {
    var hex: [40]u8 = undefined;
    _ = std.fmt.bufPrint(&hex, "{x}", .{oid}) catch return error.Invalid;
    var path: [41]u8 = undefined;
    path[0..2].* = hex[0..2].*;
    path[2] = '/';
    @memcpy(path[3..], hex[2..]);
    var objects = git.openDir(io, "objects", .{ .iterate = false, .follow_symlinks = false }) catch return error.Unsupported;
    defer objects.close(io);
    var sub = objects.openDir(io, path[0..2], .{ .iterate = false, .follow_symlinks = false }) catch return error.Unsupported;
    defer sub.close(io);
    const compressed = try readBounded(allocator, io, sub, path[3..], max_object_bytes);
    defer allocator.free(compressed);
    var input = Io.Reader.fixed(compressed);
    var inflate_buf: [std.compress.flate.max_window_len]u8 = undefined;
    var inflate: std.compress.flate.Decompress = .init(&input, .zlib, &inflate_buf);
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    _ = inflate.reader.streamRemaining(&output.writer) catch return error.Invalid;
    if (output.written().len > max_object_bytes) return error.TooLarge;
    return allocator.dupe(u8, output.written());
}

fn treeFile(allocator: Allocator, io: Io, git: Dir, commit: Oid, relative: []const u8) Error!?[]u8 {
    const raw = try object(allocator, io, git, commit);
    defer allocator.free(raw);
    const header_end = std.mem.indexOfScalar(u8, raw, 0) orelse return error.Invalid;
    if (!std.mem.startsWith(u8, raw, "commit ")) return error.Invalid;
    const body = raw[header_end + 1 ..];
    const tree_line = std.mem.indexOf(u8, body, "tree ") orelse return error.Invalid;
    const tree = parseHexOid(body[tree_line + 5 ..]) orelse return error.Invalid;
    return treeWalk(allocator, io, git, tree, relative);
}

fn treeWalk(allocator: Allocator, io: Io, git: Dir, oid: Oid, wanted: []const u8) Error!?[]u8 {
    const raw = try object(allocator, io, git, oid);
    defer allocator.free(raw);
    const nul = std.mem.indexOfScalar(u8, raw, 0) orelse return error.Invalid;
    var pos = nul + 1;
    while (pos < raw.len) {
        const mode_end = std.mem.indexOfScalarPos(u8, raw, pos, ' ') orelse return error.Invalid;
        const name_end = std.mem.indexOfScalarPos(u8, raw, mode_end + 1, 0) orelse return error.Invalid;
        if (name_end + 21 > raw.len) return error.Invalid;
        const name = raw[mode_end + 1 .. name_end];
        const oid_ptr = raw[name_end + 1 .. name_end + 21];
        var child: Oid = undefined;
        @memcpy(&child, oid_ptr);
        const slash = std.mem.indexOfScalar(u8, wanted, '/');
        const component = if (slash) |i| wanted[0..i] else wanted;
        if (std.mem.eql(u8, component, name)) {
            if (slash) |i| {
                if (!std.mem.startsWith(u8, raw[pos..mode_end], "40000")) return error.Unsupported;
                return treeWalk(allocator, io, git, child, wanted[i + 1 ..]);
            }
            if (std.mem.startsWith(u8, raw[pos..mode_end], "40000")) return error.Unsupported;
            const blob = try object(allocator, io, git, child);
            defer allocator.free(blob);
            const blob_nul = std.mem.indexOfScalar(u8, blob, 0) orelse return error.Invalid;
            if (!std.mem.startsWith(u8, blob, "blob ")) return error.Invalid;
            return @as(?[]u8, try allocator.dupe(u8, blob[blob_nul + 1 ..]));
        }
        pos = name_end + 21;
    }
    return null;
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
