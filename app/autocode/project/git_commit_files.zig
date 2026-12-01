//! Files one commit changed against its first parent, read from verified local objects.
const std = @import("std");
const contract = @import("autocode_project_contract");
const git = @import("git.zig");
const history = @import("git_history.zig");
const objects = @import("git_history_objects.zig");
const Model = @import("root.zig").Model;
const Allocator = std.mem.Allocator;
const Oid = objects.Oid;
const Error = objects.Error;
const Result = contract.GitCommitFiles;
const Status = contract.GitChange.Status;
const max_files = 2048;
const max_depth = 32;
const max_text = 256 * 1024;
const regular = 0o100000;

/// A missing, malformed, or oversized commit yields a status, never a guessed list.
pub fn scan(model: *Model, commit: Oid, cancel: *const std.atomic.Value(bool)) error{Canceled}!Result {
    try objects.check(cancel);
    var result: Result = .{ .arena = .init(model.allocator), .commit = commit };
    errdefer result.deinit();
    const dir = history.openRepo(model.io, model.root) catch |err| {
        result.status = history.statusFor(err);
        return result;
    };
    defer dir.close(model.io);
    var store: objects.Store = .{ .a = model.allocator, .io = model.io, .dir = dir, .cancel = cancel, .reads_left = 8192, .bytes_left = 64 * 1024 * 1024 };
    defer store.deinit();
    var walk: Walk = .{ .model = model, .store = &store, .arena = result.arena.allocator() };
    walk.fill(commit) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        // A size bound leaves a true but incomplete list; any other failure lists nothing.
        error.TooLarge => walk.limited = true,
        else => {
            result.status = history.statusFor(err);
            return result;
        },
    };
    std.mem.sortUnstable(Result.File, walk.rows.items, {}, struct {
        fn less(_: void, l: Result.File, r: Result.File) bool {
            return std.mem.lessThan(u8, l.path, r.path);
        }
    }.less);
    result.files = walk.rows.items;
    result.limited = walk.limited;
    return result;
}

const Walk = struct {
    model: *Model,
    store: *objects.Store,
    arena: Allocator,
    rows: std.ArrayList(Result.File) = .empty,
    limited: bool = false,
    text_bytes: usize = 4 * 1024 * 1024,

    fn fill(self: *Walk, commit: Oid) Error!void {
        const head = try self.store.commitBase(commit);
        const base = if (head.parent) |parent| (try self.store.commitBase(parent)).tree else null;
        try self.compare(base, head.tree, "", 0);
    }

    /// Both trees are canonical, so one ordered merge visits each name once.
    fn compare(self: *Walk, before: ?Oid, after: ?Oid, prefix: []const u8, depth: usize) Error!void {
        if (before != null and after != null and std.mem.eql(u8, &before.?, &after.?)) return;
        if (depth >= max_depth) return error.TooLarge;
        const old_raw = if (before) |id| try self.store.read(id, "tree", 4 * 1024 * 1024) else null;
        defer if (old_raw) |raw| self.store.a.free(raw);
        const new_raw = if (after) |id| try self.store.read(id, "tree", 4 * 1024 * 1024) else null;
        defer if (new_raw) |raw| self.store.a.free(raw);
        var old: objects.TreeIterator = .{ .body = if (old_raw) |raw| git.payload(raw) else "", .cancel = self.store.cancel };
        var new: objects.TreeIterator = .{ .body = if (new_raw) |raw| git.payload(raw) else "", .cancel = self.store.cancel };
        var l = try old.next();
        var r = try new.next();
        while (l != null or r != null) {
            const order: std.math.Order = if (l == null) .gt else if (r == null) .lt else std.mem.order(u8, l.?.name, r.?.name);
            const left = if (order != .gt) l else null;
            const right = if (order != .lt) r else null;
            try self.entry(prefix, left, right, depth);
            if (left != null) l = try old.next();
            if (right != null) r = try new.next();
        }
    }

    fn entry(self: *Walk, prefix: []const u8, before: ?objects.TreeEntry, after: ?objects.TreeEntry, depth: usize) Error!void {
        const name = (before orelse after.?).name;
        if (before != null and after != null and before.?.mode == after.?.mode and std.mem.eql(u8, &before.?.oid, &after.?.oid)) return;
        const path = if (prefix.len == 0) try self.arena.dupe(u8, name) else try std.fmt.allocPrint(self.arena, "{s}/{s}", .{ prefix, name });
        if (self.model.excluded(path) or self.model.protected(path)) return;
        const old_dir = if (before) |e| e.mode == 0o40000 else false;
        const new_dir = if (after) |e| e.mode == 0o40000 else false;
        if (old_dir or new_dir) try self.compare(if (old_dir) before.?.oid else null, if (new_dir) after.?.oid else null, path, depth + 1);
        // A directory replacing a file (or the reverse) also changes the file side.
        const old_file = if (before != null and !old_dir) before else null;
        const new_file = if (after != null and !new_dir) after else null;
        if (old_file == null and new_file == null) return;
        if (self.rows.items.len == max_files) {
            self.limited = true;
            return;
        }
        const status: Status = if (old_file == null) .added else if (new_file == null) .deleted else .modified;
        try self.rows.append(self.arena, .{ .path = path, .status = status, .diff = try self.diff(old_file, new_file) });
    }

    fn diff(self: *Walk, before: ?objects.TreeEntry, after: ?objects.TreeEntry) Error!?contract.GitChange.Diff {
        const old = (try self.text(before)) orelse return null;
        const new = (try self.text(after)) orelse return null;
        return .{ .before = old, .after = new };
    }

    /// Empty text for an absent side; null when the side cannot be shown as text.
    fn text(self: *Walk, side: ?objects.TreeEntry) Error!?[]const u8 {
        const e = side orelse return "";
        // Keep reads for trees; a skipped text only hides the inline diff.
        if (e.mode & 0o170000 != regular or self.text_bytes == 0 or self.store.reads_left < 256) return null;
        const raw = self.store.read(e.oid, "blob", @min(max_text, self.text_bytes) + 32) catch |err| switch (err) {
            error.TooLarge => return null,
            else => return err,
        };
        defer self.store.a.free(raw);
        const bytes = git.payload(raw);
        if (git.textLines(bytes) == null) return null;
        self.text_bytes -|= bytes.len;
        return try self.arena.dupe(u8, bytes);
    }
};

test {
    _ = @import("git_commit_files_test.zig");
}
