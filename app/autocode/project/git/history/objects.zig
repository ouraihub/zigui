//! Budgeted, typed object reads for history and historical files.
const std = @import("std");
const git = @import("../repository.zig");
const editor = @import("../../editor_file.zig");
const Commit = @import("autocode_project_contract").GitHistory.Commit;
pub const Oid = @import("autocode_project_contract").GitOid;
pub const Error = git.Error || error{Canceled};
pub const Cancel = ?*const std.atomic.Value(bool);
pub const max_parents = 16;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;
const mib = 1024 * 1024;

pub fn check(cancel: Cancel) error{Canceled}!void {
    if (cancel) |flag| if (flag.load(.acquire)) return error.Canceled;
}

pub const Store = struct {
    a: Allocator,
    io: Io,
    dir: Dir,
    cancel: Cancel,
    bytes_left: usize = 32 * mib,
    reads_left: usize = 1024,
    packs: git.PackCache = .{},

    pub fn deinit(self: *Store) void {
        self.packs.deinit(self.a, self.io);
    }

    pub fn read(self: *Store, id: Oid, kind: []const u8, limit: usize) Error![]u8 {
        try check(self.cancel);
        if (self.reads_left == 0 or self.bytes_left < 64) return error.TooLarge;
        self.reads_left -= 1;
        const cap = @min(limit, self.bytes_left);
        const raw = git.readTypedObjectCached(self.a, self.io, self.dir, id, kind, cap, &self.packs, self.cancel) catch |err| {
            // A failed inflate can consume the whole limit without yielding a buffer.
            if (err == error.TooLarge or err == error.Invalid) self.bytes_left -= cap;
            return err;
        };
        self.bytes_left -= raw.len;
        errdefer self.a.free(raw);
        try check(self.cancel);
        return raw;
    }

    pub fn commit(self: *Store, arena: Allocator, id: Oid) Error!struct { tree: Oid, row: Commit } {
        const raw = try self.read(id, "commit", 256 * 1024);
        defer self.a.free(raw);
        var parents: [max_parents]Oid = undefined;
        const headers = try commitHeaders(git.payload(raw), id, &parents, self.cancel);
        const message = std.mem.trimStart(u8, headers.message, " \t\r\n");
        const summary = std.mem.trimEnd(u8, message[0 .. std.mem.indexOfScalar(u8, message, '\n') orelse message.len], " \t\r");
        return .{ .tree = headers.tree, .row = .{
            .oid = id,
            .parents = try arena.dupe(Oid, headers.parents),
            .author = try displayText(arena, headers.author.name, 256),
            .timestamp = headers.author.timestamp,
            .summary = try displayText(arena, summary, 512),
        } };
    }

    /// Get verified parent links without allocating display metadata.
    pub fn commitParents(self: *Store, id: Oid, parents: *[max_parents]Oid) Error![]const Oid {
        const raw = try self.read(id, "commit", 256 * 1024);
        defer self.a.free(raw);
        return (try commitHeaders(git.payload(raw), id, parents, self.cancel)).parents;
    }

    /// Verified tree and first parent: the base Git uses for a commit's own changes.
    pub fn commitBase(self: *Store, id: Oid) Error!struct { tree: Oid, parent: ?Oid } {
        const raw = try self.read(id, "commit", 256 * 1024);
        defer self.a.free(raw);
        var parents: [max_parents]Oid = undefined;
        const headers = try commitHeaders(git.payload(raw), id, &parents, self.cancel);
        return .{ .tree = headers.tree, .parent = if (headers.parents.len != 0) headers.parents[0] else null };
    }

    /// Null means absent from a verified tree. Non-regular entries are unsupported.
    pub fn fileOid(self: *Store, tree: Oid, relative: []const u8) Error!?Oid {
        if (!editor.validRelative(relative)) return error.Unsupported;
        if (std.mem.count(u8, relative, "/") >= 32) return error.TooLarge;
        var parts = std.mem.splitScalar(u8, relative, '/');
        var node = tree;
        while (parts.next()) |part| {
            const raw = try self.read(node, "tree", 4 * mib);
            defer self.a.free(raw);
            const entry = (try findTreeEntry(git.payload(raw), part, self.cancel)) orelse return null;
            if (parts.peek() == null) {
                if (entry.mode != 0o100644 and entry.mode != 0o100755) return error.Unsupported;
                return entry.oid;
            }
            if (entry.mode != 0o40000) return error.Unsupported;
            node = entry.oid;
        }
        unreachable;
    }
};

const CommitHeaders = struct { tree: Oid, parents: []const Oid, author: Author, message: []const u8 };

fn commitHeaders(body: []const u8, id: Oid, parents: *[max_parents]Oid, cancel: Cancel) Error!CommitHeaders {
    const tree = try git.commitTree(body);
    var count: usize = 0;
    var author: ?Author = null;
    var in_parents = true;
    const tail = body[46..];
    const separator = std.mem.indexOf(u8, tail, "\n\n") orelse return error.Invalid;
    var headers = std.mem.splitScalar(u8, tail[0..separator], '\n');
    while (headers.next()) |line| {
        try check(cancel);
        if (line.len == 0) return error.Invalid;
        if (std.mem.startsWith(u8, line, "parent ")) {
            if (!in_parents) return error.Invalid;
            if (count == parents.len) return error.TooLarge;
            parents[count] = git.validHeadOid(line[7..]) orelse return error.Invalid;
            if (std.mem.eql(u8, &id, &parents[count])) return error.Invalid;
            count += 1;
        } else {
            in_parents = false;
            if (std.mem.startsWith(u8, line, "author ")) {
                if (author != null) return error.Invalid;
                author = try parseAuthor(line[7..]);
            } else if (std.mem.startsWith(u8, line, "tree ")) return error.Invalid;
        }
    }
    return .{ .tree = tree, .parents = parents[0..count], .author = author orelse return error.Invalid, .message = tail[separator + 2 ..] };
}

pub const TreeEntry = struct { name: []const u8, mode: u32, oid: Oid };

/// Yields one tree's entries, rejecting malformed records and non-canonical order.
pub const TreeIterator = struct {
    body: []const u8,
    cancel: Cancel,
    previous: ?TreeEntry = null,

    pub fn next(self: *TreeIterator) Error!?TreeEntry {
        const body = self.body;
        if (body.len == 0) return null;
        try check(self.cancel);
        const mode_end = std.mem.indexOfScalar(u8, body[0..@min(7, body.len)], ' ') orelse return error.Invalid;
        const name_end = std.mem.indexOfScalarPos(u8, body, mode_end + 1, 0) orelse return error.Invalid;
        if (body.len - name_end - 1 < 20) return error.Invalid;
        for (body[0..mode_end]) |ch| if (ch < '0' or ch > '7') return error.Invalid;
        const mode = std.fmt.parseInt(u32, body[0..mode_end], 8) catch return error.Invalid;
        switch (mode) {
            0o40000, 0o100644, 0o100755, 0o120000, 0o160000 => {},
            else => return error.Unsupported,
        }
        const name = body[mode_end + 1 .. name_end];
        if (name.len == 0 or std.mem.indexOfScalar(u8, name, '/') != null or
            std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return error.Invalid;
        const entry: TreeEntry = .{ .name = name, .mode = mode, .oid = body[name_end + 1 ..][0..20].* };
        if (std.mem.allEqual(u8, &entry.oid, 0)) return error.Invalid;
        // Strict order also rules out duplicate names.
        if (self.previous) |prev| if (!treeLess(prev, entry)) return error.Invalid;
        self.previous = entry;
        self.body = body[name_end + 21 ..];
        return entry;
    }
};

fn findTreeEntry(tree: []const u8, wanted: []const u8, cancel: Cancel) Error!?TreeEntry {
    var entries: TreeIterator = .{ .body = tree, .cancel = cancel };
    var found: ?TreeEntry = null;
    while (try entries.next()) |entry| {
        if (std.mem.eql(u8, wanted, entry.name)) found = entry;
    }
    return found;
}

fn treeLess(a: TreeEntry, b: TreeEntry) bool {
    const n = @min(a.name.len, b.name.len);
    return switch (std.mem.order(u8, a.name[0..n], b.name[0..n])) {
        .lt => true,
        .gt => false,
        .eq => blk: {
            if (a.name.len == b.name.len) break :blk false;
            const ac = if (a.name.len > n) a.name[n] else if (a.mode == 0o40000) @as(u8, '/') else 0;
            const bc = if (b.name.len > n) b.name[n] else if (b.mode == 0o40000) @as(u8, '/') else 0;
            break :blk ac < bc;
        },
    };
}

const Author = struct { name: []const u8, timestamp: i64 };

fn parseAuthor(text: []const u8) Error!Author {
    const end = std.mem.lastIndexOfScalar(u8, text, '>') orelse return error.Invalid;
    const start = std.mem.lastIndexOfScalar(u8, text[0..end], '<') orelse return error.Invalid;
    var rest = std.mem.tokenizeScalar(u8, text[end + 1 ..], ' ');
    const seconds = rest.next() orelse return error.Invalid;
    const zone = rest.next() orelse return error.Invalid;
    if (zone.len != 5 or (zone[0] != '+' and zone[0] != '-') or rest.next() != null) return error.Invalid;
    for (zone[1..]) |ch| if (!std.ascii.isDigit(ch)) return error.Invalid;
    const digits = if (seconds[0] == '-') seconds[1..] else seconds;
    for (digits) |ch| if (!std.ascii.isDigit(ch)) return error.Invalid;
    return .{
        .name = std.mem.trimEnd(u8, text[0..start], " \t"),
        .timestamp = std.fmt.parseInt(i64, seconds, 10) catch return error.Invalid,
    };
}

fn displayText(arena: Allocator, text: []const u8, limit: usize) Error![]const u8 {
    // Legacy encoded metadata cannot safely be shown as UTF-8. Keep graph topology.
    if (!std.unicode.utf8ValidateSlice(text)) return "�";
    var n = @min(text.len, limit);
    while (n < text.len and text[n] & 0xc0 == 0x80) n -= 1;
    const copy = try arena.dupe(u8, text[0..n]);
    for (copy) |*ch| if (ch.* < 0x20 or ch.* == 0x7f) {
        ch.* = ' ';
    };
    return copy;
}

/// Caller owns the bytes. Null is a verified missing path, never a missing object.
pub fn readCommitFile(a: Allocator, io: Io, gitdir: Dir, id: Oid, relative: []const u8, cancel: Cancel) Error!?[]u8 {
    if (!editor.validRelative(relative)) return error.Unsupported;
    var store: Store = .{ .a = a, .io = io, .dir = gitdir, .cancel = cancel };
    defer store.deinit();
    const tree = blk: {
        const raw = try store.read(id, "commit", 256 * 1024);
        defer a.free(raw);
        break :blk try git.commitTree(git.payload(raw));
    };
    const oid = (try store.fileOid(tree, relative)) orelse return null;
    const raw = try store.read(oid, "blob", editor.max_bytes + 32);
    defer a.free(raw);
    const bytes = git.payload(raw);
    if (bytes.len > editor.max_bytes) return error.TooLarge;
    return try a.dupe(u8, bytes);
}
