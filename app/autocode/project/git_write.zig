//! Explicit local SHA-1 Git writes. No external commands or Git configuration is applied.
const std = @import("std");
const builtin = @import("builtin");
const git = @import("git.zig");
const index = @import("git_index.zig");
const fs = @import("git_write_fs.zig");
const objects = @import("git_write_objects.zig");
const hunks = @import("git_write_hunk.zig");
const Oid = objects.Oid;
const Entry = objects.Entry;
const Io = std.Io;
const Dir = Io.Dir;
const File = Io.File;
const Allocator = std.mem.Allocator;
const Sha = std.crypto.hash.Sha1;
const max_index = 16 * 1024 * 1024;
const max_packed_refs = 2 * 1024 * 1024;

pub const Commit = struct {
    title: []const u8,
    name: []const u8,
    email: []const u8,
    index_digest: ?Oid = null,
    head_oid: ?Oid = null,
    head_digest: Oid,
    reviewed_files: usize,
};

const Batch = @import("autocode_project_contract").GitBatch;
pub const Hunk = hunks.Hunk;

pub const Action = union(enum) {
    init: []const u8,
    stage: []const u8,
    unstage: []const u8,
    stage_all: Batch,
    unstage_all: Batch,
    hunk: Hunk,
    commit: Commit,
};

pub fn run(gpa: Allocator, io: Io, root_path: []const u8, inode: File.INode, private_patterns: []const []const u8, action: Action) !void {
    const root = try fs.openRoot(io, root_path, inode);
    defer root.dir.close(io);
    switch (action) {
        .init => |branch| return init(io, root, root_path, branch),
        .stage, .unstage => |path| try fs.checkPrivate(private_patterns, path),
        .hunk => |hunk| try fs.checkPrivate(private_patterns, hunk.path),
        .stage_all, .unstage_all => |batch| {
            if (batch.paths.len == 0 or batch.paths.len > 2048) return error.TooLarge;
            for (batch.paths) |path| try fs.checkPrivate(private_patterns, path);
        },
        .commit => |details| try validateCommit(details),
    }
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const git_stat = try fs.info(io, root.dir, ".git") orelse return error.NotRepository;
    if (git_stat.kind != .directory) return error.Unsupported;
    const git_dir = try fs.requireDir(io, root.dir, ".git", false);
    defer git_dir.dir.close(io);
    if (git_dir.inode != git_stat.inode) return error.WorkspaceChanged;
    const dirs = try validateLayout(a, io, git_dir.dir);
    defer dirs.close(io);

    // Keep all ref/index lock paths held through the final consistency check.
    var index_lock = try fs.Lock.acquire(io, git_dir.dir, "index.lock");
    defer index_lock.release(io);
    const packed_lock = try fs.Lock.acquire(io, git_dir.dir, "packed-refs.lock");
    defer packed_lock.release(io);
    var head_lock = try fs.Lock.acquire(io, git_dir.dir, "HEAD.lock");
    defer head_lock.release(io);
    const head_text = try git.readOptional(a, io, git_dir.dir, "HEAD", 256) orelse return error.Unsupported;
    if (action == .commit and !std.mem.eql(u8, &digest(head_text), &action.commit.head_digest)) return error.HeadChanged;
    const full_ref = try refName(head_text);
    const ref = full_ref["refs/heads/".len..];
    const packed_refs = try git.readOptional(a, io, git_dir.dir, "packed-refs", max_packed_refs);
    // Packing can prune the parent directories of a nested branch.
    const ref_dir = try openRefParent(io, dirs.heads, ref, packed_refs != null);
    defer if (ref_dir.dir.handle != dirs.heads.dir.handle) ref_dir.dir.close(io);
    const ref_base = basename(ref);
    const ref_lock_name = try std.mem.concat(a, u8, &.{ ref_base, ".lock" });
    var ref_lock = try fs.Lock.acquire(io, ref_dir.dir, ref_lock_name);
    defer ref_lock.release(io);
    const ref_text = try git.readOptional(a, io, ref_dir.dir, ref_base, 128);
    const packed_oid = try packedRefOid(packed_refs, full_ref);
    const head_oid = if (ref_text) |raw| git.validHeadOid(stripEol(raw)) orelse return error.Unsupported else packed_oid;
    const raw_index = try git.readOptional(a, io, git_dir.dir, "index", max_index);
    const guards: ?struct { ?Oid, Oid, ?Oid } = switch (action) {
        inline .stage_all, .unstage_all, .hunk => |review| .{ review.head_oid, review.head_digest, review.index_digest },
        else => null,
    };
    if (guards) |review| {
        if (!std.meta.eql(head_oid, review[0]) or !std.mem.eql(u8, &digest(head_text), &review[1])) return error.HeadChanged;
        const index_digest: ?Oid = if (raw_index) |raw| digest(raw) else null;
        if (!std.meta.eql(index_digest, review[2])) return error.IndexChanged;
    }
    if (action == .commit and !std.meta.eql(head_oid, action.commit.head_oid)) return error.HeadChanged;
    if (action == .commit and (raw_index == null or action.commit.index_digest == null or
        !std.mem.eql(u8, &digest(raw_index.?), &action.commit.index_digest.?))) return error.IndexChanged;
    if (raw_index == null and head_oid != null) return error.Unsupported; // Never rebuild a missing tracked index.
    var entries = try readIndex(a, raw_index, if (action == .commit) private_patterns else null);
    var store: objects.Objects = .{ .a = a, .io = io, .git_dir = git_dir.dir, .dir = dirs.objects.dir };
    defer store.deinit();
    const head = try store.headEntries(head_oid);
    var hunk_plan: hunks.Plan = undefined;
    switch (action) {
        .init => unreachable,
        .stage, .unstage, .stage_all, .unstage_all => {
            const staging = action == .stage or action == .stage_all;
            const single = [1][]const u8{if (action == .stage) action.stage else if (action == .unstage) action.unstage else ""};
            const paths = switch (action) {
                .stage, .unstage => &single,
                .stage_all, .unstage_all => |batch| batch.paths,
                else => unreachable,
            };
            var changed = false;
            var bytes_left: usize = 32 * 1024 * 1024;
            for (paths) |path| changed = (try updatePath(&store, root.dir, &entries, head, path, staging, &bytes_left)) or changed;
            if (!changed) return;
            try objects.validate(entries.items);
            try index_lock.prepare(io, try encodeIndex(a, entries.items));
        },
        .hunk => |hunk| {
            if (builtin.os.tag == .windows) {
                try refuseAliases(entries.items, hunk.path);
                try refuseAliases(head, hunk.path);
            }
            hunk_plan = try hunks.plan(&store, root.dir, hunk, objects.get(entries.items, hunk.path), objects.get(head, hunk.path));
            if (hunk.kind != .restore) {
                if (!try objects.update(a, &entries, hunk.path, try hunk_plan.entry(&store, hunk.path))) return;
                try objects.validate(entries.items);
                try index_lock.prepare(io, try encodeIndex(a, entries.items));
            }
        },
        .commit => |details| {
            try store.verifyChanges(entries.items, head, private_patterns, details.reviewed_files);
            const tree = try store.writeTree(entries.items, 0);
            const commit_oid = try writeCommit(a, io, &store, details, tree, head_oid);
            var buffer: [41]u8 = undefined;
            try ref_lock.prepare(io, try std.fmt.bufPrint(&buffer, "{x}\n", .{&commit_oid}));
        },
    }
    // Detect removal or replacement of the workspace/repository dirs before publish.
    const current = try fs.openRoot(io, root_path, inode);
    defer current.dir.close(io);
    try fs.checkDir(io, current.dir, ".git", git_dir.inode);
    try fs.checkDir(io, git_dir.dir, "objects", dirs.objects.inode);
    if ((try packInode(io, dirs.objects.dir)) != dirs.pack_inode) return error.WorkspaceChanged;
    try fs.checkDir(io, git_dir.dir, "refs", dirs.refs.inode);
    try fs.checkDir(io, dirs.refs.dir, "heads", dirs.heads.inode);
    const current_ref = try openRefParent(io, dirs.heads, ref, false);
    defer if (current_ref.dir.handle != dirs.heads.dir.handle) current_ref.dir.close(io);
    if (current_ref.inode != ref_dir.inode) return error.WorkspaceChanged;
    try checkUnchanged(a, io, git_dir.dir, "HEAD", 256, head_text, error.HeadChanged);
    try checkUnchanged(a, io, ref_dir.dir, ref_base, 128, ref_text, error.HeadChanged);
    try checkUnchanged(a, io, git_dir.dir, "index", max_index, raw_index, error.IndexChanged);
    try checkUnchanged(a, io, git_dir.dir, "packed-refs", max_packed_refs, packed_refs, error.HeadChanged);
    try index_lock.check(io);
    try packed_lock.check(io);
    try head_lock.check(io);
    try ref_lock.check(io);
    switch (action) {
        .commit => try ref_lock.publish(io, ref_base, ref_text != null),
        .hunk => |hunk| {
            if (hunk.kind == .restore) return fs.replaceWorkFile(a, io, current.dir, hunk.path, hunk_plan.work.?, hunk_plan.bytes.?);
            if (hunk.kind == .stage) try fs.checkWorkFile(hunk_plan.work, try fs.workFile(a, io, current.dir, hunk.path));
            try index_lock.publish(io, "index", raw_index != null);
        },
        .stage, .unstage, .stage_all, .unstage_all => try index_lock.publish(io, "index", raw_index != null),
        .init => unreachable,
    }
}

fn updatePath(store: *objects.Objects, root: Dir, entries: *std.ArrayList(Entry), head: []const Entry, path: []const u8, stage: bool, bytes_left: *usize) !bool {
    if (builtin.os.tag == .windows) {
        try refuseAliases(entries.items, path);
        try refuseAliases(head, path);
    }
    const baseline = objects.get(head, path);
    const work = if (stage) try fs.workFile(store.a, store.io, root, path) else null;
    defer if (work) |item| store.a.free(item.bytes);
    const old = objects.get(entries.items, path);
    const next = if (!stage) baseline else if (work) |item| blk: {
        if (item.bytes.len > bytes_left.*) return error.TooLarge;
        bytes_left.* -= item.bytes.len;
        break :blk Entry{
            .path = path,
            .oid = git.blobOid(item.bytes),
            .mode = if (builtin.os.tag != .windows) item.mode else if (old orelse baseline) |tracked| tracked.mode else item.mode,
        };
    } else if (old != null) null else return error.FileNotFound;
    const changed = try objects.update(store.a, entries, path, next);
    if (next) |entry| {
        if (!stage and !changed) return false;
        if (work != null and changed) {
            _ = try store.put("blob", work.?.bytes, entry.oid);
        } else {
            const raw = try store.read("blob", entry.oid);
            store.a.free(raw);
        }
    }
    return changed;
}

fn checkUnchanged(a: Allocator, io: Io, dir: Dir, name: []const u8, limit: usize, expected: ?[]const u8, changed: anyerror) !void {
    const actual = try git.readOptional(a, io, dir, name, limit);
    defer if (actual) |raw| a.free(raw);
    if ((actual == null) != (expected == null) or (actual != null and !std.mem.eql(u8, actual.?, expected.?))) return changed;
}

fn packedRefOid(raw: ?[]const u8, target: []const u8) !?Oid {
    var found: ?Oid = null;
    var lines = std.mem.splitScalar(u8, raw orelse return null, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 or line[0] == '#' or line[0] == '^') continue;
        if (line.len <= 41 or line[40] != ' ') return error.Invalid;
        const name = std.mem.trimEnd(u8, line[41..], "\r");
        if (!std.mem.startsWith(u8, name, "refs/") or std.mem.indexOfAny(u8, name, " \t\r\x00") != null) return error.Invalid;
        if (builtin.os.tag == .windows and !std.unicode.utf8ValidateSlice(name)) return error.Invalid;
        if (refPrefix("refs/replace", name) or refPrefix(name, target) or refPrefix(target, name)) return error.Unsupported;
        if (!refEqual(name, target)) continue;
        if (found != null or !std.mem.eql(u8, name, target)) return error.Invalid;
        found = git.validHeadOid(line[0..40]) orelse return error.Invalid;
    }
    return found;
}

fn refPrefix(prefix: []const u8, name: []const u8) bool {
    var end = name.len;
    while (std.mem.lastIndexOfScalar(u8, name[0..end], '/')) |slash| : (end = slash) {
        if (refEqual(prefix, name[0..slash])) return true;
    }
    return false;
}

fn refEqual(a: []const u8, b: []const u8) bool {
    return if (builtin.os.tag == .windows) std.os.windows.eqlIgnoreCaseWtf8(a, b) else std.mem.eql(u8, a, b);
}

fn basename(path: []const u8) []const u8 {
    return path[(if (std.mem.lastIndexOfScalar(u8, path, '/')) |i| i + 1 else 0)..];
}

fn stripEol(raw: []const u8) []const u8 {
    const line = if (std.mem.endsWith(u8, raw, "\n")) raw[0 .. raw.len - 1] else raw;
    return if (std.mem.endsWith(u8, line, "\r")) line[0 .. line.len - 1] else line;
}

fn refName(text: []const u8) ![]const u8 {
    const line = stripEol(text);
    const prefix = "ref: refs/heads/";
    if (!std.mem.startsWith(u8, line, prefix) or !fs.validBranch(line[prefix.len..])) return error.Unsupported;
    return line["ref: ".len..];
}

fn openRefParent(io: Io, heads: fs.Directory, ref: []const u8, create: bool) !fs.Directory {
    var out = heads;
    errdefer if (out.dir.handle != heads.dir.handle) out.dir.close(io);
    var parts = std.mem.splitScalar(u8, ref, '/');
    while (parts.next()) |part| {
        if (parts.peek() == null) break;
        const before = try fs.info(io, out.dir, part);
        if (before == null and create) out.dir.createDir(io, part, .default_dir) catch |err| if (err != error.PathAlreadyExists) return err;
        const next = try fs.requireDir(io, out.dir, part, false);
        if (before != null and next.inode != before.?.inode) {
            next.dir.close(io);
            return error.WorkspaceChanged;
        }
        if (out.dir.handle != heads.dir.handle) out.dir.close(io);
        out = next;
    }
    return out;
}

fn init(io: Io, root: fs.Directory, path: []const u8, branch: []const u8) !void {
    if (!fs.validBranch(branch)) return error.InvalidBranch;
    if (try fs.info(io, root.dir, ".git") != null) return error.AlreadyRepository;
    // Prepare the complete repository away from .git; publish with no replacement.
    var random: [8]u8 = undefined;
    io.random(&random);
    var temp_buf: [32]u8 = undefined;
    const temp = try std.fmt.bufPrint(&temp_buf, ".zigui-git-init-{x}", .{&random});
    try root.dir.createDir(io, temp, .default_dir);
    const git_dir = try fs.requireDir(io, root.dir, temp, false);
    defer git_dir.dir.close(io);
    errdefer if (fs.checkDir(io, root.dir, temp, git_dir.inode)) |_| {
        root.dir.deleteTree(io, temp) catch {};
    } else |_| {};
    {
        try git_dir.dir.createDir(io, "refs", .default_dir);
        const refs = try fs.requireDir(io, git_dir.dir, "refs", false);
        defer refs.dir.close(io);
        try refs.dir.createDir(io, "heads", .default_dir);
        try refs.dir.createDir(io, "tags", .default_dir);
        try git_dir.dir.createDir(io, "objects", .default_dir);
        const store = try fs.requireDir(io, git_dir.dir, "objects", false);
        defer store.dir.close(io);
        try store.dir.createDir(io, "info", .default_dir);
        try store.dir.createDir(io, "pack", .default_dir);
        if (std.mem.indexOfScalar(u8, branch, '/') != null) {
            const heads = try fs.requireDir(io, refs.dir, "heads", false);
            defer heads.dir.close(io);
            const parent = try openRefParent(io, heads, branch, true);
            parent.dir.close(io);
        }
        var buffer: [256]u8 = undefined;
        try writeNew(io, git_dir.dir, "HEAD", try std.fmt.bufPrint(&buffer, "ref: refs/heads/{s}\n", .{branch}));
        try writeNew(io, git_dir.dir, "config", "[core]\n\trepositoryformatversion = 0\n\tbare = false\n\tfilemode = " ++ (if (builtin.os.tag == .windows) "false" else "true") ++ "\n");
    }
    const current = try fs.openRoot(io, path, root.inode);
    defer current.dir.close(io);
    try fs.checkDir(io, current.dir, temp, git_dir.inode);
    root.dir.renamePreserve(temp, root.dir, ".git", io) catch |err| {
        if (try fs.info(io, root.dir, ".git") != null) return error.AlreadyRepository;
        return err;
    };
}

fn writeNew(io: Io, dir: Dir, name: []const u8, bytes: []const u8) !void {
    const file = try dir.createFile(io, name, .{ .exclusive = true });
    defer file.close(io);
    try file.writeStreamingAll(io, bytes);
    try file.sync(io);
}

const Layout = struct {
    objects: fs.Directory,
    refs: fs.Directory,
    heads: fs.Directory,
    pack_inode: ?File.INode,

    fn close(self: Layout, io: Io) void {
        self.heads.dir.close(io);
        self.refs.dir.close(io);
        self.objects.dir.close(io);
    }
};

fn packInode(io: Io, objects_dir: Dir) !?File.INode {
    const stat = try fs.info(io, objects_dir, "pack") orelse return null;
    if (stat.kind != .directory) return error.Unsupported;
    return stat.inode;
}

fn validateLayout(a: Allocator, io: Io, dir: Dir) !Layout {
    try fs.requireAbsent(io, dir, &.{
        "commondir",   "gitdir",      "config.worktree", "worktrees",    "reftable",  "MERGE_HEAD",   "CHERRY_PICK_HEAD",
        "REVERT_HEAD", "REBASE_HEAD", "rebase-apply",    "rebase-merge", "sequencer", "BISECT_START", "shallow",
    });
    try fs.checkConfig(a, io, dir);
    const store = try fs.requireDir(io, dir, "objects", false);
    errdefer store.dir.close(io);
    if (try fs.info(io, store.dir, "info") != null) {
        const info = (try fs.requireDir(io, store.dir, "info", false)).dir;
        defer info.close(io);
        try fs.requireAbsent(io, info, &.{ "alternates", "http-alternates", "grafts" });
    }
    if (try fs.info(io, dir, "info") != null) {
        const info = (try fs.requireDir(io, dir, "info", false)).dir;
        defer info.close(io);
        try fs.requireAbsent(io, info, &.{ "grafts", "sparse-checkout" });
    }
    const refs = try fs.requireDir(io, dir, "refs", false);
    errdefer refs.dir.close(io);
    try fs.requireEmpty(io, refs.dir, "replace");
    const heads = try fs.requireDir(io, refs.dir, "heads", false);
    errdefer heads.dir.close(io);
    return .{ .objects = store, .refs = refs, .heads = heads, .pack_inode = try packInode(io, store.dir) };
}

fn digest(bytes: []const u8) Oid {
    var hash: Oid = undefined;
    Sha.hash(bytes, &hash, .{});
    return hash;
}

fn readIndex(a: Allocator, raw: ?[]const u8, patterns: ?[]const []const u8) !std.ArrayList(Entry) {
    const data = raw orelse return .empty;
    var reader = try index.Reader.init(data, objects.max_entries);
    var out = try std.ArrayList(Entry).initCapacity(a, reader.remaining);
    while (reader.remaining != 0) {
        const start = reader.pos;
        const entry = (try reader.next()).?;
        if (patterns) |p| try fs.checkPrivate(p, entry.path);
        const path_start = if (data[start + 60] & 0x40 == 0) start + 62 else return error.Unsupported;
        if (!std.mem.allEqual(u8, data[path_start + entry.path.len .. reader.pos], 0)) return error.Invalid;
        if (!fs.validPath(entry.path) or entry.conflict or entry.intent_to_add or
            entry.skip_worktree or !objects.regular(entry.mode) or std.mem.allEqual(u8, &entry.oid, 0)) return error.Unsupported;
        out.appendAssumeCapacity(.{ .path = entry.path, .oid = entry.oid, .mode = entry.mode, .index_record = data[start..reader.pos] });
    }
    try finishIndex(reader);
    try objects.validate(out.items);
    return out;
}

fn finishIndex(reader: index.Reader) !void {
    const cancel: std.atomic.Value(bool) = .init(false);
    reader.finish(&cancel) catch |err| switch (err) {
        error.Canceled => unreachable,
        else => |e| return e,
    };
    var rest = reader.body[reader.pos..];
    while (rest.len != 0) {
        // Only discard understood cache extensions; e.g. do not discard REUC's
        // recorded conflict resolutions or rewrite a linked/sparse index.
        const signature = rest[0..4];
        for ([_][]const u8{ "TREE", "UNTR", "FSMN", "EOIE", "IEOT" }) |cache| {
            if (std.mem.eql(u8, signature, cache)) break;
        } else return error.Unsupported;
        const len = std.mem.readInt(u32, rest[4..8], .big);
        rest = rest[8 + len ..];
    }
}

fn refuseAliases(entries: []const Entry, path: []const u8) !void {
    for (entries) |entry| {
        var left = std.mem.splitScalar(u8, entry.path, '/');
        var right = std.mem.splitScalar(u8, path, '/');
        while (left.next()) |component| {
            const requested = right.next() orelse break;
            if (std.mem.eql(u8, component, requested)) continue;
            if (std.os.windows.eqlIgnoreCaseWtf8(component, requested)) return error.UnsafePath;
            break;
        }
    }
}

fn encodeIndex(a: Allocator, entries: []const Entry) ![]const u8 {
    var len: usize = 12 + Sha.digest_length;
    for (entries) |entry| len += if (entry.index_record.len != 0) entry.index_record.len else entrySize(entry.path);
    if (len > max_index) return error.TooLarge;
    const raw = try a.alloc(u8, len);
    @memcpy(raw[0..4], "DIRC");
    std.mem.writeInt(u32, raw[4..8], 2, .big);
    std.mem.writeInt(u32, raw[8..12], @intCast(entries.len), .big);
    var pos: usize = 12;
    for (entries) |entry| {
        if (entry.index_record.len != 0) {
            @memcpy(raw[pos..][0..entry.index_record.len], entry.index_record);
            pos += entry.index_record.len;
            continue;
        }
        const out = raw[pos..][0..entrySize(entry.path)];
        @memset(out, 0); // Force Git to re-stat just the touched path.
        std.mem.writeInt(u32, out[24..28], entry.mode, .big);
        @memcpy(out[40..60], &entry.oid);
        std.mem.writeInt(u16, out[60..62], @intCast(@min(entry.path.len, 0xfff)), .big);
        @memcpy(out[62..][0..entry.path.len], entry.path);
        pos += out.len;
    }
    raw[pos..][0..Sha.digest_length].* = digest(raw[0..pos]);
    return raw;
}

fn entrySize(path: []const u8) usize {
    return std.mem.alignForward(usize, 63 + path.len, 8);
}

fn validateCommit(details: Commit) !void {
    if (!validMessage(details.title) or !validText(details.name, 1024) or !validText(details.email, 1024) or
        std.mem.indexOfAny(u8, details.name, "<>") != null or std.mem.indexOfAny(u8, details.email, "<> ") != null) return error.InvalidCommit;
}

fn validMessage(text: []const u8) bool {
    if (text.len > 4096 or !std.unicode.utf8ValidateSlice(text)) return false;
    const title = text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len];
    if (!validText(title, 4096)) return false;
    for (text) |ch| if ((ch < 32 and ch != '\n' and ch != '\t') or ch == 127) return false;
    return true;
}

fn validText(text: []const u8, max: usize) bool {
    if (text.len > max or std.mem.trim(u8, text, " ").len == 0 or !std.unicode.utf8ValidateSlice(text)) return false;
    for (text) |ch| if (ch < 32 or ch == 127) return false;
    return true;
}

fn writeCommit(a: Allocator, io: Io, store: *objects.Objects, details: Commit, tree: Oid, head: ?Oid) !Oid {
    var writer: Io.Writer.Allocating = .init(a);
    defer writer.deinit();
    const out = &writer.writer;
    try out.print("tree {x}\n", .{&tree});
    if (head) |oid| try out.print("parent {x}\n", .{&oid});
    const seconds = Io.Timestamp.now(io, .real).toSeconds();
    try out.print("author {s} <{s}> {d} +0000\ncommitter {s} <{s}> {d} +0000\n\n{s}\n", .{
        details.name, details.email, seconds, details.name, details.email, seconds, details.title,
    });
    return store.put("commit", writer.written(), null);
}

test {
    _ = @import("git_write_test.zig");
}
