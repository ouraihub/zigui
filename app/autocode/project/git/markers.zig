//! Saved-file Git gutter. Stage marks are mapped through unchanged index lines.
const std = @import("std");
const git = @import("repository.zig");
const history = @import("history/history.zig");
const project = @import("../root.zig");
const Dir = std.Io.Dir;
const Mark = git.Mark;
const Cancel = std.atomic.Value(bool);

pub fn read(model: *project.Model, path: []const u8, current: []const u8, cancel: *const Cancel) ![]Mark {
    const io = model.io;
    const a = model.allocator;
    const dir = try history.openRepo(io, model.root);
    defer dir.close(io);
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const temp = arena.allocator();
    const index = try indexed(temp, io, dir, path, cancel);
    const default_branch = model.scanPolicy().git_default_branch;
    const head = try git.readHead(temp, io, dir, cancel);
    const oid = if (default_branch)
        (try history.resolveDefaultMergeBase(a, io, dir, head orelse return error.Unsupported, cancel)) orelse return error.Unsupported
    else
        head;
    const base = if (oid) |id| try history.readCommitFile(temp, io, dir, id, path, cancel) else null;
    if (base == null and index == null) return error.Unsupported; // Not tracked.
    const work = try lines(temp, current);
    const old = try lines(temp, base orelse "");
    if (default_branch) return compare(a, temp, old, null, work, cancel);
    return compare(a, temp, old, try lines(temp, index orelse ""), work, cancel);
}

fn indexed(a: std.mem.Allocator, io: std.Io, dir: Dir, path: []const u8, cancel: *const Cancel) !?[]const u8 {
    const raw = try git.readOptional(a, io, dir, "index", 8 * 1024 * 1024) orelse return null;
    var reader = try @import("index.zig").Reader.init(raw, 40_000);
    var oid: ?[20]u8 = null;
    while (try reader.next()) |entry| {
        if (cancel.load(.acquire)) return error.Canceled;
        if (!std.mem.eql(u8, entry.path, path)) continue;
        if (oid != null or entry.conflict or entry.skip_worktree or entry.mode & 0o170000 != 0o100000) return error.Unsupported;
        if (!entry.intent_to_add) oid = entry.oid;
    }
    try reader.finish(cancel);
    const id = oid orelse return null;
    var packs: git.PackCache = .{};
    defer packs.deinit(a, io);
    return git.payload(try git.readTypedObjectCached(a, io, dir, id, "blob", 256 * 1024 + 32, &packs, cancel));
}

fn lines(a: std.mem.Allocator, text: []const u8) ![][]const u8 {
    if (text.len > 256 * 1024) return error.TooLarge;
    const n = git.textLines(text) orelse return error.Unsupported;
    if (n > git.max_mark_lines) return error.TooLarge;
    const out = try a.alloc([]const u8, n);
    var iter = std.mem.splitScalar(u8, text, '\n');
    for (out) |*line| line.* = std.mem.trimEnd(u8, iter.next().?, "\r");
    return out;
}

const Line = struct { old: ?usize = null, kind: ?Mark.Kind = null };

fn compare(a: std.mem.Allocator, temp: std.mem.Allocator, base: [][]const u8, index: ?[][]const u8, work: [][]const u8, cancel: *const Cancel) ![]Mark {
    const work_rows = try alignLines(temp, index orelse base, work, cancel);
    const staged_rows = if (index) |middle| try alignLines(temp, base, middle, cancel) else null;
    var output: std.ArrayList(Mark) = .empty;
    errdefer output.deinit(a);
    for (work_rows, 0..) |row, number| {
        if (row.kind) |kind| {
            try output.append(a, .{ .line = number, .kind = kind });
        } else if (row.old != null and staged_rows != null) {
            if (staged_rows.?[row.old.?].kind) |kind| try output.append(a, .{ .line = number, .kind = kind, .staged = true });
        } else if (work.len == 0 and index != null and index.?.len == 0 and base.len != 0) {
            try output.append(a, .{ .line = 0, .kind = .deleted, .staged = true });
        }
    }
    return output.toOwnedSlice(a);
}

fn alignLines(a: std.mem.Allocator, old: [][]const u8, new: [][]const u8, cancel: *const Cancel) ![]Line {
    const rows = try a.alloc(Line, @max(1, new.len));
    @memset(rows, .{});
    var near: usize = 0;
    while (near < @min(old.len, new.len) and eql(old[near], new[near])) : (near += 1) rows[near].old = near;
    var x = old.len;
    var y = new.len;
    while (x > near and y > near and eql(old[x - 1], new[y - 1])) {
        x -= 1;
        y -= 1;
        rows[y].old = x;
    }
    const width = y - near + 1;
    const cells = (x - near + 1) * width;
    // A distant reordering may exceed the local comparison budget. Don't invent changed lines.
    if (cells > 1_048_576 or (x - near) * (y - near) * @max(maxWidth(old[near..x]), maxWidth(new[near..y])) > 16 * 1024 * 1024) return error.TooLarge;
    if (x == near or y == near) {
        markGap(rows, x - near, near, y);
        return rows;
    }
    const lcs = try a.alloc(u16, cells);
    @memset(lcs, 0);
    var i = x;
    while (i > near) {
        i -= 1;
        if (cancel.load(.acquire)) return error.Canceled;
        var j = y;
        while (j > near) {
            j -= 1;
            const at = (i - near) * width + j - near;
            lcs[at] = if (eql(old[i], new[j])) 1 + lcs[at + width + 1] else @max(lcs[at + width], lcs[at + 1]);
        }
    }
    i = near;
    var j = near;
    var before = near;
    var after = near;
    while (i < x and j < y) {
        const at = (i - near) * width + j - near;
        if (eql(old[i], new[j])) {
            markGap(rows, i - before, after, j);
            rows[j].old = i;
            i += 1;
            j += 1;
            before = i;
            after = j;
        } else if (lcs[at + width] >= lcs[at + 1]) i += 1 else j += 1;
    }
    markGap(rows, x - before, after, y);
    return rows;
}

fn markGap(rows: []Line, deleted: usize, start: usize, end: usize) void {
    if (start == end) {
        if (deleted != 0) rows[@min(start, rows.len - 1)].kind = .deleted;
    } else for (rows[start..end]) |*row| {
        row.kind = if (deleted != 0) .modified else .added;
    }
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn maxWidth(items: [][]const u8) usize {
    var width: usize = 0;
    for (items) |item| width = @max(width, item.len);
    return width;
}

test "Git gutter maps staged lines through insertions without marking the unchanged middle" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const canceled: Cancel = .init(false);
    const marks = try compare(t.allocator, a, try lines(a, "old\nkeep\nend\n"), try lines(a, "stage\nkeep\nend\n"), try lines(a, "new\nstage\nkeep\nchanged\n"), &canceled);
    defer t.allocator.free(marks);
    try t.expectEqualSlices(Mark, &.{ .{ .line = 0, .kind = .added }, .{ .line = 1, .kind = .modified, .staged = true }, .{ .line = 3, .kind = .modified } }, marks);
}
