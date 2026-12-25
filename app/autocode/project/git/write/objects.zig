//! SHA-1 object storage and bounded tree comparison for the write backend.
const std = @import("std");
const git = @import("../repository.zig");
const fs = @import("../fs.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;
const Sha = std.crypto.hash.Sha1;

pub const Oid = [Sha.digest_length]u8;
pub const max_entries = 40_000;
pub const max_depth = 32;
pub const Entry = struct {
    path: []const u8,
    oid: Oid,
    mode: u32,
    index_record: []const u8 = "",

    pub fn lessThan(_: void, a: Entry, b: Entry) bool {
        return std.mem.order(u8, a.path, b.path) == .lt;
    }

    pub fn same(a: Entry, b: Entry) bool {
        return a.mode == b.mode and std.mem.eql(u8, &a.oid, &b.oid);
    }
};

pub fn regular(mode: u32) bool {
    return mode == 0o100644 or mode == 0o100755;
}

pub fn find(entries: []const Entry, path: []const u8) usize {
    var lo: usize = 0;
    var hi: usize = entries.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (std.mem.order(u8, entries[mid].path, path) == .lt) lo = mid + 1 else hi = mid;
    }
    return lo;
}

pub fn get(entries: []const Entry, path: []const u8) ?Entry {
    const at = find(entries, path);
    return if (at < entries.len and std.mem.eql(u8, entries[at].path, path)) entries[at] else null;
}

pub fn validate(entries: []const Entry) !void {
    for (entries, 0..) |entry, i| {
        if (i != 0 and !Entry.lessThan({}, entries[i - 1], entry)) return error.Invalid;
        if (std.mem.count(u8, entry.path, "/") >= max_depth) return error.TooLarge;
        var end = entry.path.len;
        while (std.mem.lastIndexOfScalar(u8, entry.path[0..end], '/')) |slash| {
            if (get(entries, entry.path[0..slash]) != null) return error.Unsupported;
            end = slash;
        }
    }
}

pub fn update(a: Allocator, entries: *std.ArrayList(Entry), path: []const u8, next: ?Entry) !bool {
    const at = find(entries.items, path);
    const exists = at < entries.items.len and std.mem.eql(u8, entries.items[at].path, path);
    if (exists and next != null and Entry.same(entries.items[at], next.?)) return false;
    if (next) |item| {
        if (exists) {
            entries.items[at] = item;
        } else {
            if (entries.items.len == max_entries) return error.TooLarge;
            try entries.insert(a, at, item);
        }
    } else if (exists) {
        _ = entries.orderedRemove(at);
    } else return false;
    return true;
}

pub const Objects = struct {
    a: Allocator,
    io: Io,
    git_dir: Dir,
    dir: Dir,
    read_budget: usize = 128 * 1024 * 1024,
    visits: usize = max_entries,
    path_budget: usize = 16 * 1024 * 1024,
    cache: git.PackCache = .{},

    pub fn deinit(self: *Objects) void {
        self.cache.deinit(self.a, self.io);
    }

    pub fn put(self: *Objects, kind: []const u8, body: []const u8, known_oid: ?Oid) !Oid {
        var header_buf: [32]u8 = undefined;
        const header = try std.fmt.bufPrint(&header_buf, "{s} {d}\x00", .{ kind, body.len });
        if (body.len + header.len > git.max_object_bytes) return error.TooLarge;
        const oid = known_oid orelse blk: {
            var hash: Sha = .init(.{});
            hash.update(header);
            hash.update(body);
            break :blk hash.finalResult();
        };
        const hex = std.fmt.bytesToHex(oid, .lower);
        const prefix = hex[0..2];
        const name = hex[2..];
        self.dir.createDir(self.io, prefix, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
        const sub = try fs.requireDir(self.io, self.dir, prefix, false);
        defer sub.dir.close(self.io);
        if (try fs.info(self.io, sub.dir, name) != null) {
            const existing = try self.read(kind, oid);
            defer self.a.free(existing);
            if (!std.mem.eql(u8, git.payload(existing), body)) return error.Invalid;
            return oid;
        }
        var atomic = try sub.dir.createFileAtomic(self.io, name, .{});
        defer atomic.deinit(self.io);
        var writer_buf: [4096]u8 = undefined;
        var writer = atomic.file.writerStreaming(self.io, &writer_buf);
        var compress_buf: [4096]u8 = undefined;
        var zlib = try std.compress.flate.Compress.Raw.init(&writer.interface, &compress_buf, .zlib);
        try zlib.writer.writeAll(header);
        try zlib.writer.writeAll(body);
        try zlib.finish();
        try writer.interface.flush();
        try atomic.file.sync(self.io);
        try fs.checkDir(self.io, self.dir, prefix, sub.inode);
        atomic.link(self.io) catch |err| switch (err) {
            error.PathAlreadyExists => {
                const existing = try self.read(kind, oid);
                defer self.a.free(existing);
                if (!std.mem.eql(u8, git.payload(existing), body)) return error.Invalid;
            },
            else => return err,
        };
        return oid;
    }

    pub fn read(self: *Objects, kind: []const u8, oid: Oid) ![]u8 {
        if (self.read_budget == 0) return error.TooLarge;
        const raw = git.readTypedObjectCached(self.a, self.io, self.git_dir, oid, kind, @min(self.read_budget, git.max_object_bytes), &self.cache, null) catch |err|
            return if (err == error.ReadFailed) error.Unsupported else err;
        errdefer self.a.free(raw);
        if (raw.len > @min(self.read_budget, git.max_object_bytes)) return error.TooLarge;
        self.read_budget -= raw.len;
        return raw;
    }

    pub fn verifyChanges(self: *Objects, entries: []const Entry, head: []const Entry, patterns: []const []const u8, reviewed: usize) !void {
        var changed: usize = 0;
        for (entries) |entry| {
            const before = get(head, entry.path);
            if (before != null and Entry.same(before.?, entry)) continue;
            changed += 1;
            if (changed > reviewed) return error.UnreviewedChanges;
        }
        for (head) |entry| {
            if (get(entries, entry.path) != null) continue;
            try fs.checkPrivate(patterns, entry.path);
            changed += 1;
            if (changed > reviewed) return error.UnreviewedChanges;
        }
        if (changed == 0) return error.NothingToCommit;
        if (changed != reviewed) return error.UnreviewedChanges;
        for (entries) |entry| {
            const before = get(head, entry.path);
            if (before != null and std.mem.eql(u8, &before.?.oid, &entry.oid)) continue;
            self.a.free(try self.read("blob", entry.oid));
        }
    }

    pub fn headEntries(self: *Objects, head: ?Oid) ![]const Entry {
        const oid = head orelse return &.{};
        const parent = try self.read("commit", oid);
        defer self.a.free(parent);
        const body = git.payload(parent);
        if (body.len < 46 or !std.mem.startsWith(u8, body, "tree ") or body[45] != '\n') return error.Invalid;
        const tree = git.validHeadOid(body[5..45]) orelse return error.Invalid;
        var entries: std.ArrayList(Entry) = .empty;
        try self.readTree(tree, "", 0, &entries);
        std.mem.sort(Entry, entries.items, {}, Entry.lessThan);
        try validate(entries.items);
        return entries.items;
    }

    fn readTree(self: *Objects, oid: Oid, prefix: []const u8, depth: usize, entries: *std.ArrayList(Entry)) anyerror!void {
        if (depth >= max_depth) return error.TooLarge;
        const raw = try self.read("tree", oid);
        defer self.a.free(raw);
        var body = git.payload(raw);
        var previous: ?struct { name: []const u8, directory: bool } = null;
        while (body.len != 0) {
            if (self.visits == 0) return error.TooLarge;
            self.visits -= 1;
            const mode_end = std.mem.indexOfScalar(u8, body, ' ') orelse return error.Invalid;
            const mode: u32 = if (std.mem.eql(u8, body[0..mode_end], "40000")) 0o40000 else if (std.mem.eql(u8, body[0..mode_end], "100644")) 0o100644 else if (std.mem.eql(u8, body[0..mode_end], "100755")) 0o100755 else return error.Unsupported;
            const name_end = std.mem.indexOfScalarPos(u8, body, mode_end + 1, 0) orelse return error.Invalid;
            const name = body[mode_end + 1 .. name_end];
            if (body.len - name_end - 1 < Sha.digest_length or std.mem.indexOfScalar(u8, name, '/') != null or
                !fs.validPath(name)) return error.Unsupported;
            const directory = mode == 0o40000;
            if (previous) |prev| {
                if (std.mem.eql(u8, prev.name, name) or treeOrder(prev.name, prev.directory, name, directory) != .lt)
                    return error.Invalid;
            }
            previous = .{ .name = name, .directory = directory };
            const child = body[name_end + 1 ..][0..Sha.digest_length].*;
            if (std.mem.allEqual(u8, &child, 0)) return error.Invalid;
            body = body[name_end + 1 + Sha.digest_length ..];
            if (prefix.len + name.len >= 4096 or prefix.len + name.len > self.path_budget) return error.TooLarge;
            self.path_budget -= prefix.len + name.len;
            var path_buf: [4096]u8 = undefined;
            const path = try std.fmt.bufPrint(&path_buf, "{s}{s}", .{ prefix, name });
            if (directory) {
                path_buf[path.len] = '/';
                const before = entries.items.len;
                try self.readTree(child, path_buf[0 .. path.len + 1], depth + 1, entries);
                if (before == entries.items.len) return error.Unsupported; // Would drop an empty subtree.
            } else {
                try entries.append(self.a, .{ .path = try self.a.dupe(u8, path), .oid = child, .mode = mode });
            }
        }
    }

    pub fn writeTree(self: *Objects, entries: []const Entry, prefix_len: usize) anyerror!Oid {
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(self.a);
        var i: usize = 0;
        while (i < entries.len) {
            const entry = entries[i];
            const tail = entry.path[prefix_len..];
            // Full index byte order is also Git tree order: a directory's
            // descendants compare with the slash where a leaf ends at NUL.
            const sep = std.mem.indexOfScalar(u8, tail, '/');
            const name = tail[0 .. sep orelse tail.len];
            const mode = if (sep != null) "40000" else if (entry.mode == 0o100755) "100755" else "100644";
            const oid = if (sep) |slash| blk: {
                const prefix = entry.path[0 .. prefix_len + slash + 1];
                var next = i + 1;
                while (next < entries.len and std.mem.startsWith(u8, entries[next].path, prefix)) : (next += 1) {}
                defer i = next;
                break :blk try self.writeTree(entries[i..next], prefix.len);
            } else blk: {
                i += 1;
                break :blk entry.oid;
            };
            try body.appendSlice(self.a, mode);
            try body.append(self.a, ' ');
            try body.appendSlice(self.a, name);
            try body.append(self.a, 0);
            try body.appendSlice(self.a, &oid);
        }
        return self.put("tree", body.items, null);
    }
};

fn treeOrder(a: []const u8, a_dir: bool, b: []const u8, b_dir: bool) std.math.Order {
    const n = @min(a.len, b.len);
    const prefix = std.mem.order(u8, a[0..n], b[0..n]);
    if (prefix != .eq) return prefix;
    const a_ch = if (a.len > n) a[n] else if (a_dir) @as(u8, '/') else 0;
    const b_ch = if (b.len > n) b[n] else if (b_dir) @as(u8, '/') else 0;
    return std.math.order(a_ch, b_ch);
}
