//! Bounded local Git status. No processes, repository configuration, filters, or link following.
const std = @import("std");
const builtin = @import("builtin");
const project = @import("root.zig");
const git = @import("git.zig");
const git_index = @import("git_index.zig");
const Directory = @import("links.zig").Directory;
const Ignore = @import("autocode_project_patterns").Ignore;
const contract = @import("autocode_project_contract");
const Change = contract.GitChange;
const Result = contract.GitPanelResult;
const Dir = std.Io.Dir;
const File = std.Io.File;
const Sha = std.crypto.hash.Sha1;
const Oid = [Sha.digest_length]u8;
const Error = git.Error || error{Canceled};
const mib = 1024 * 1024;
const max_depth = 32;
const max_entries = 40_000;
const max_rows = 2048;
const max_file = 2 * mib;
const max_stats_file = 256 * 1024;
const regular: u32 = 0o100000;
const symlink: u32 = 0o120000;
const gitlink: u32 = 0o160000;

pub fn scan(model: *project.Model, cancel: *const std.atomic.Value(bool)) error{Canceled}!Result {
    if (cancel.load(.acquire)) return error.Canceled;
    const info = model.root.statFile(model.io, ".git", .{ .follow_symlinks = false }) catch |err|
        return if (err == error.FileNotFound) .not_repository else .unavailable;
    if (info.kind != .directory) return .unsupported;
    const dir = (Directory.open(model.io, model.root, ".git", false) catch return .unavailable).dir;
    defer dir.close(model.io);
    var snapshot: Result.Snapshot = .{ .arena = .init(model.allocator) };
    errdefer snapshot.arena.deinit();
    fill(model, dir, cancel, &snapshot) catch |err| {
        if (err == error.Canceled) return error.Canceled;
        snapshot.arena.deinit();
        return switch (err) {
            error.Unsupported, error.Invalid, error.TooLarge => .unsupported,
            else => .unavailable,
        };
    };
    return .{ .ready = snapshot };
}

const Entry = struct { mode: u32, oid: Oid };
const Pair = struct {
    head: ?Entry = null,
    index: ?Entry = null,
    conflict: bool = false,
    skip_worktree: bool = false,
    intent_to_add: bool = false,
};

const Scan = struct {
    model: *project.Model,
    gitdir: Dir,
    cancel: *const std.atomic.Value(bool),
    snapshot: *Result.Snapshot,
    paths: std.StringArrayHashMapUnmanaged(Pair) = .{},
    rows: std.ArrayList(Change) = .empty,
    path_bytes: usize = 0,
    tree_visits: usize = max_entries,
    work_visits: usize = max_entries,
    object_bytes: usize = 32 * mib,
    file_bytes: usize = 32 * mib,
    stats_bytes: usize = 4 * mib,
    diff_bytes: usize = 4 * mib,
    ignore_work: usize = 8 * mib,
    ignore_bytes: usize = 512 * 1024,

    fn check(self: *Scan) Error!void {
        if (self.cancel.load(.acquire)) return error.Canceled;
    }

    fn include(self: *Scan, path: []const u8) bool {
        if (!project.editor_file.validRelative(path) or self.model.excluded(path)) return false;
        const private = self.model.scanPolicy().protected orelse &.{};
        var end = path.len;
        while (end != 0) {
            if (project.privatePath(private, path[0..end])) return false;
            end = std.mem.lastIndexOfScalar(u8, path[0..end], '/') orelse 0;
        }
        return true;
    }

    fn pair(self: *Scan, path: []const u8) Error!*Pair {
        if (self.paths.getPtr(path)) |found| return found;
        if (path.len > 8 * mib - self.path_bytes or self.paths.count() >= 2 * max_entries) return error.TooLarge;
        self.path_bytes += path.len;
        const owned = try self.snapshot.arena.allocator().dupe(u8, path);
        const out = try self.paths.getOrPut(self.model.allocator, owned);
        out.value_ptr.* = .{};
        return out.value_ptr;
    }

    fn append(self: *Scan, change: Change) Error!void {
        if (self.rows.items.len == max_rows) {
            self.snapshot.limited = true;
            return;
        }
        try self.rows.append(self.snapshot.arena.allocator(), change);
    }

    fn object(self: *Scan, id: Oid, kind: []const u8, limit: usize) Error![]u8 {
        if (self.object_bytes < 64) return error.TooLarge;
        const allocator = self.model.allocator;
        const bytes = git.looseObject(allocator, self.model.io, self.gitdir, id, @min(limit, self.object_bytes)) catch |err|
            return if (err == error.ReadFailed) error.Unsupported else err;
        errdefer allocator.free(bytes);
        self.object_bytes -= bytes.len;
        const end = std.mem.indexOfScalar(u8, bytes, 0) orelse return error.Invalid;
        if (end <= kind.len or !std.mem.startsWith(u8, bytes, kind) or bytes[kind.len] != ' ') return error.Invalid;
        const size = std.fmt.parseInt(usize, bytes[kind.len + 1 .. end], 10) catch return error.Invalid;
        if (size != bytes.len - end - 1) return error.Invalid;
        var actual: Oid = undefined;
        Sha.hash(bytes, &actual, .{});
        if (!std.mem.eql(u8, &id, &actual)) return error.Invalid;
        return bytes;
    }

    fn readTree(self: *Scan, id: Oid, prefix: []const u8, depth: usize) Error!void {
        try self.check();
        if (depth >= max_depth) {
            self.snapshot.limited = true;
            return;
        }
        if (self.tree_visits == 0) return error.TooLarge;
        self.tree_visits -= 1;
        const raw = try self.object(id, "tree", 4 * mib);
        defer self.model.allocator.free(raw);
        var pos = std.mem.indexOfScalar(u8, raw, 0).? + 1;
        while (pos < raw.len) {
            try self.check();
            if (self.tree_visits == 0) return error.TooLarge;
            self.tree_visits -= 1;
            const mode_end = std.mem.indexOfScalarPos(u8, raw, pos, ' ') orelse return error.Invalid;
            if (mode_end - pos > 6) return error.Invalid;
            const mode = std.fmt.parseInt(u32, raw[pos..mode_end], 8) catch return error.Invalid;
            const name_end = std.mem.indexOfScalarPos(u8, raw, mode_end + 1, 0) orelse return error.Invalid;
            if (raw.len - name_end - 1 < Sha.digest_length) return error.Invalid;
            const name = raw[mode_end + 1 .. name_end];
            if (std.mem.indexOfScalar(u8, name, '/') != null or name.len == 0) return error.Invalid;
            pos = name_end + 1 + Sha.digest_length;
            const child = raw[name_end + 1 ..][0..Sha.digest_length].*;
            var buf: [4096]u8 = undefined;
            const path = join(&buf, prefix, name) orelse {
                self.snapshot.limited = true;
                continue;
            };
            if (!self.include(path)) continue;
            if (mode == 0o40000) {
                try self.readTree(child, path, depth + 1);
            } else {
                if (!git_index.validMode(mode)) return error.Unsupported;
                const p = try self.pair(path);
                if (p.head != null) return error.Invalid;
                p.head = .{ .mode = mode, .oid = child };
            }
        }
    }

    fn readIndex(self: *Scan, raw: []const u8) Error!void {
        var reader = try git_index.Reader.init(raw, max_entries);
        while (reader.remaining != 0) {
            try self.check();
            const entry = (try reader.next()).?;
            if (!self.include(entry.path)) continue;
            if (std.mem.count(u8, entry.path, "/") >= max_depth) {
                self.snapshot.limited = true;
                continue;
            }
            const p = try self.pair(entry.path);
            if (entry.conflict) {
                p.conflict = true;
            } else {
                if (p.index != null) return error.Invalid;
                p.index = .{ .mode = entry.mode, .oid = entry.oid };
                p.skip_worktree = entry.skip_worktree;
                p.intent_to_add = entry.intent_to_add;
            }
        }
        try reader.finish(self.cancel);
    }

    fn inspect(self: *Scan, path: []const u8, before: Pair) Error!void {
        try self.check();
        var row: Change = .{ .path = path };
        const index = if (before.intent_to_add) null else before.index;
        row.staged = if (before.conflict) .conflict else delta(before.head, index);
        if (row.staged != null and row.staged != .conflict and regularOrMissing(before.head) and regularOrMissing(index)) {
            row.staged_diff = try self.stagedDiff(before.head, index);
            row.staged_stats = stats(row.staged_diff);
        }
        const parent = self.openParent(path) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => {
                if (index != null and !before.skip_worktree and !before.conflict) {
                    row.worktree = .deleted;
                    if (regularOrMissing(index)) row.worktree_diff = try self.stagedDiff(index, null);
                    row.worktree_stats = stats(row.worktree_diff);
                }
                if (row.staged != null or row.worktree != null) try self.append(row);
                return;
            },
            else => {
                self.snapshot.limited = true;
                if (row.staged != null) try self.append(row);
                return;
            },
        };
        defer if (parent.owned) parent.dir.close(self.model.io);
        const name = std.Io.Dir.path.basename(path);
        const info = parent.dir.statFile(self.model.io, name, .{ .follow_symlinks = false }) catch |err| blk: {
            if (err != error.FileNotFound) self.snapshot.limited = true else if (index != null and !before.conflict and !before.skip_worktree) {
                row.worktree = .deleted;
                if (regularOrMissing(index)) row.worktree_diff = try self.stagedDiff(index, null);
                row.worktree_stats = stats(row.worktree_diff);
            }
            break :blk null;
        };
        if (info) |stat| {
            row.openable = stat.kind == .file;
            if (!before.conflict and !before.skip_worktree) {
                if (index) |entry| {
                    row.worktree = try self.compare(parent.dir, name, stat, entry, &row.worktree_diff);
                    row.worktree_stats = stats(row.worktree_diff);
                } else if (before.intent_to_add and row.openable) {
                    row.worktree = .added;
                    row.worktree_diff = try self.addedDiff(parent.dir, name, stat.size);
                    row.worktree_stats = stats(row.worktree_diff);
                }
            }
        }
        if (row.staged != null or row.worktree != null) try self.append(row);
    }

    fn openParent(self: *Scan, path: []const u8) !struct { dir: Dir, owned: bool } {
        const io = self.model.io;
        var dir = self.model.root;
        var owned = false;
        errdefer if (owned) dir.close(io);
        var parts = std.mem.splitScalar(u8, path, '/');
        while (parts.next()) |part| {
            if (parts.peek() == null) break;
            const info = try dir.statFile(io, part, .{ .follow_symlinks = false });
            if (info.kind == .sym_link) return error.UnsafePath;
            if (info.kind != .directory) return error.NotDir;
            const next = (try Directory.open(io, dir, part, false)).dir;
            if (owned) dir.close(io);
            dir = next;
            owned = true;
        }
        return .{ .dir = dir, .owned = owned };
    }

    fn compare(self: *Scan, dir: Dir, name: []const u8, stat: File.Stat, tracked: Entry, diff: *?Change.Diff) Error!?Change.Status {
        const mode = tracked.mode & 0o170000;
        if (mode == gitlink and stat.kind == .directory) {
            self.snapshot.limited = true; // No submodule inspection.
            return null;
        }
        if (mode == symlink and stat.kind == .sym_link) {
            var target: [4096]u8 = undefined;
            const n = dir.readLink(self.model.io, name, &target) catch target.len;
            if (n >= target.len) {
                self.snapshot.limited = true;
                return null;
            }
            return if (git.matchesBlob(target[0..n], tracked.oid)) null else .modified;
        }
        if (stat.kind == .directory) return .deleted;
        if (stat.kind != .file) return .modified;
        const mode_changed = builtin.os.tag != .windows and mode == regular and
            ((@backingInt(stat.permissions) & 0o100 != 0) != (tracked.mode & 0o100 != 0));
        if (mode != regular and !(builtin.os.tag == .windows and mode == symlink)) return .modified;
        const limit = @min(max_file, self.file_bytes);
        if (stat.size > limit or limit == 0) {
            self.snapshot.limited = true;
            return if (mode_changed) .modified else null;
        }
        const data = git.readBounded(self.model.allocator, self.model.io, dir, name, limit) catch {
            self.snapshot.limited = true;
            return if (mode_changed) .modified else null;
        };
        defer self.model.allocator.free(data);
        self.file_bytes -= data.len;
        try self.check();
        if (git.matchesBlob(data, tracked.oid)) return if (mode_changed) .modified else null;
        if (mode == regular and data.len <= max_stats_file) {
            if (self.blob(tracked.oid)) |raw| {
                defer self.model.allocator.free(raw);
                diff.* = try self.retainDiff(git.payload(raw), data);
            }
        }
        return .modified;
    }

    fn blob(self: *Scan, id: Oid) ?[]u8 {
        if (self.stats_bytes == 0 or self.cancel.load(.acquire)) return null;
        const limit = @min(max_stats_file, self.stats_bytes);
        const raw = self.object(id, "blob", limit) catch {
            self.stats_bytes -= limit;
            return null;
        };
        self.stats_bytes -= raw.len;
        return raw;
    }

    fn stagedDiff(self: *Scan, before: ?Entry, after: ?Entry) Error!?Change.Diff {
        const old: ?[]u8 = if (before) |entry| self.blob(entry.oid) orelse return null else null;
        defer if (old) |raw| self.model.allocator.free(raw);
        const new: ?[]u8 = if (after) |entry| self.blob(entry.oid) orelse return null else null;
        defer if (new) |raw| self.model.allocator.free(raw);
        return self.retainDiff(if (old) |raw| git.payload(raw) else "", if (new) |raw| git.payload(raw) else "");
    }

    fn retainDiff(self: *Scan, before: []const u8, after: []const u8) Error!?Change.Diff {
        const bytes = before.len + after.len;
        if (bytes > self.diff_bytes) return null;
        const old_lines = git.textLines(before) orelse return null;
        const new_lines = git.textLines(after) orelse return null;
        if (old_lines > git.max_mark_lines or new_lines > git.max_mark_lines) return null;
        self.diff_bytes -= bytes;
        const a = self.snapshot.arena.allocator();
        return .{ .before = try a.dupe(u8, before), .after = try a.dupe(u8, after) };
    }

    fn addedDiff(self: *Scan, dir: Dir, name: []const u8, size: u64) Error!?Change.Diff {
        const limit = @min(max_stats_file, self.stats_bytes);
        if (size > limit or limit == 0 or self.cancel.load(.acquire)) return null;
        const data = git.readBounded(self.model.allocator, self.model.io, dir, name, limit) catch {
            self.stats_bytes -= limit;
            return null;
        };
        defer self.model.allocator.free(data);
        self.stats_bytes -= @max(1, data.len);
        return self.retainDiff("", data);
    }

    fn untracked(self: *Scan, dir: Dir, prefix: []const u8, depth: usize, rules: ?*const Ignore, exclude: *const Ignore, rule_bytes: usize) Error!void {
        try self.check();
        if (depth >= max_depth or self.rows.items.len == max_rows or self.work_visits == 0) {
            self.snapshot.limited = true;
            return;
        }
        const io = self.model.io;
        if (depth != 0) {
            if (dir.statFile(io, ".git", .{ .follow_symlinks = false })) |_| {
                self.snapshot.limited = true;
                return;
            } else |err| {
                if (err != error.FileNotFound) {
                    self.snapshot.limited = true;
                    return;
                }
            }
        }
        var ignore_path: [4096]u8 = undefined;
        const ignore = try self.ignoreFile(dir, ".gitignore", join(&ignore_path, prefix, ".gitignore") orelse return error.TooLarge);
        defer if (ignore) |bytes| self.model.allocator.free(bytes);
        const layer: Ignore = .{ .parent = rules, .base_len = prefix.len, .bytes = ignore orelse "" };
        const stack = if (layer.bytes.len != 0) &layer else rules;
        var it = dir.iterate();
        while (true) {
            try self.check();
            const next = (it.next(io) catch {
                self.snapshot.limited = true;
                return;
            }) orelse break;
            if (self.work_visits == 0 or self.rows.items.len == max_rows) {
                self.snapshot.limited = true;
                return;
            }
            self.work_visits -= 1;
            var buf: [4096]u8 = undefined;
            const path = join(&buf, prefix, next.name) orelse {
                self.snapshot.limited = true;
                continue;
            };
            if (!self.include(path)) continue;
            const kind = if (next.kind == .unknown) (dir.statFile(io, next.name, .{ .follow_symlinks = false }) catch {
                self.snapshot.limited = true;
                continue;
            }).kind else next.kind;
            const directory = kind == .directory;
            if (!directory and kind != .file and kind != .sym_link) continue;
            const cost = rule_bytes + layer.bytes.len;
            if (cost > self.ignore_work) {
                self.snapshot.limited = true;
                return;
            }
            self.ignore_work -= cost;
            const decision = if (stack) |s| s.decision(path, next.name, directory) else null;
            if (decision orelse exclude.decision(path, next.name, directory) orelse false) continue;
            if (self.paths.get(path)) |p| {
                if (p.conflict or (p.index != null and (!directory or p.index.?.mode == gitlink))) continue;
            }
            if (directory) {
                const child = (Directory.open(io, dir, next.name, true) catch {
                    self.snapshot.limited = true;
                    continue;
                }).dir;
                defer child.close(io);
                try self.untracked(child, path, depth + 1, stack, exclude, cost);
            } else {
                // A recreated, staged-deleted path is both a staged deletion and untracked.
                const stat = if (kind == .file) dir.statFile(io, next.name, .{ .follow_symlinks = false }) catch null else null;
                const diff = if (stat) |s| if (s.kind == .file) try self.addedDiff(dir, next.name, s.size) else null else null;
                if (self.paths.getPtr(path)) |p| if (p.head != null) {
                    // Tracked rows precede untracked rows; bounded linear search only for this uncommon case.
                    for (self.rows.items) |*row| if (std.mem.eql(u8, row.path, path)) {
                        row.worktree = .untracked;
                        row.worktree_diff = diff;
                        row.worktree_stats = stats(diff);
                        break;
                    };
                    continue;
                };
                try self.append(.{ .path = try self.snapshot.arena.allocator().dupe(u8, path), .worktree = .untracked, .openable = stat != null and stat.?.kind == .file, .worktree_diff = diff, .worktree_stats = stats(diff) });
            }
        }
    }

    fn ignoreFile(self: *Scan, dir: Dir, name: []const u8, path: ?[]const u8) Error!?[]u8 {
        if (path) |p| if (!self.include(p)) return null;
        const limit = @min(self.ignore_bytes, 8 * 1024);
        const bytes = git.readOptional(self.model.allocator, self.model.io, dir, name, limit) catch |err| {
            self.ignore_bytes -= limit;
            if (err == error.OutOfMemory) return error.OutOfMemory;
            self.snapshot.limited = true;
            return null;
        };
        if (bytes) |data| self.ignore_bytes -= data.len;
        return bytes;
    }
};

fn fill(model: *project.Model, gitdir: Dir, cancel: *const std.atomic.Value(bool), snapshot: *Result.Snapshot) Error!void {
    var state: Scan = .{ .model = model, .gitdir = gitdir, .cancel = cancel, .snapshot = snapshot };
    defer state.paths.deinit(model.allocator);
    try state.check();
    for ([_][]const u8{ "commondir", "reftable" }) |name| {
        if (gitdir.statFile(model.io, name, .{ .follow_symlinks = false })) |_| return error.Unsupported else |err| {
            if (err != error.FileNotFound) return error.ReadFailed;
        }
    }
    if (try git.readOptional(model.allocator, model.io, gitdir, "index", 8 * mib)) |index| {
        defer model.allocator.free(index);
        try state.readIndex(index);
        snapshot.index_digest = @splat(0);
        Sha.hash(index, &snapshot.index_digest.?, .{});
    }
    const head_text = try git.readBounded(model.allocator, model.io, gitdir, "HEAD", 256);
    defer model.allocator.free(head_text);
    snapshot.head_digest = @splat(0);
    Sha.hash(head_text, &snapshot.head_digest.?, .{});
    if (try git.resolveHead(model.allocator, model.io, gitdir, head_text, cancel)) |id| {
        snapshot.head_oid = id;
        const raw = try state.object(id, "commit", 256 * 1024);
        defer model.allocator.free(raw);
        const line = git.payload(raw);
        if (line.len < 46 or !std.mem.startsWith(u8, line, "tree ") or line[45] != '\n') return error.Unsupported;
        try state.readTree(git.validHeadOid(line[5..45]) orelse return error.Unsupported, "", 0);
    }
    for (state.paths.keys(), state.paths.values()) |path, entry| try state.inspect(path, entry);
    const exclude_bytes = blk: {
        const dir = (Directory.open(model.io, gitdir, "info", false) catch |err| {
            if (err != error.FileNotFound) snapshot.limited = true;
            break :blk null;
        }).dir;
        defer dir.close(model.io);
        break :blk try state.ignoreFile(dir, "exclude", null);
    };
    defer if (exclude_bytes) |bytes| model.allocator.free(bytes);
    const exclude: Ignore = .{ .parent = null, .base_len = 0, .bytes = exclude_bytes orelse "" };
    try state.untracked(model.root, "", 0, null, &exclude, exclude.bytes.len);
    try state.check();
    snapshot.changes = state.rows.items;
}

fn stats(diff: ?Change.Diff) ?Change.Stats {
    const text = diff orelse return null;
    return git.lineStats(text.before, text.after);
}

fn join(buffer: []u8, prefix: []const u8, name: []const u8) ?[]const u8 {
    return (if (prefix.len == 0) std.fmt.bufPrint(buffer, "{s}", .{name}) else std.fmt.bufPrint(buffer, "{s}/{s}", .{ prefix, name })) catch null;
}

fn regularOrMissing(entry: ?Entry) bool {
    return if (entry) |e| e.mode & 0o170000 == regular else true;
}

fn delta(before: ?Entry, after: ?Entry) ?Change.Status {
    const a = before orelse return if (after != null) .added else null;
    const b = after orelse return .deleted;
    return if (a.mode == b.mode and std.mem.eql(u8, &a.oid, &b.oid)) null else .modified;
}
