//! Exact HEAD-matching blame for bounded, linear file history.
const std = @import("std");
const contract = @import("autocode_project_contract");
const history = @import("history.zig");
const project = @import("../../root.zig");
const objects = @import("objects.zig");
const git = @import("../repository.zig");
const editor = @import("../../editor_file.zig");
const Allocator = std.mem.Allocator;
const Result = contract.GitBlame;
const Error = objects.Error;
const max_lines = 2048;
const max_revisions = 128;
const max_diff_work = 4 * 1024 * 1024;

pub fn blame(model: *project.Model, relative: []const u8, current: []const u8, cancel: *const std.atomic.Value(bool)) error{Canceled}!Result {
    try objects.check(cancel);
    var result: Result = .{ .arena = .init(model.allocator) };
    errdefer result.deinit();
    if (!editor.validRelative(relative) or model.excluded(relative) or model.protected(relative) or current.len > editor.max_bytes) {
        result.status = .unsupported;
        return result;
    }
    const dir = history.openRepo(model.io, model.root) catch |err| {
        result.status = history.statusFor(err);
        return result;
    };
    defer dir.close(model.io);
    var store: objects.Store = .{ .a = model.allocator, .io = model.io, .dir = dir, .cancel = cancel };
    defer store.deinit();
    fill(&store, relative, current, &result) catch |err| {
        if (err == error.Canceled) return error.Canceled;
        result.status = if (result.lines.len != 0) .partial else history.statusFor(err);
    };
    return result;
}

fn fill(store: *objects.Store, path: []const u8, current: []const u8, result: *Result) Error!void {
    const a = store.a;
    const arena = result.arena.allocator();
    const head = (try git.readHead(a, store.io, store.dir, store.cancel)) orelse return error.Unsupported;
    const current_count = git.textLines(current) orelse return error.Unsupported;
    if (current_count > max_lines) return error.TooLarge;
    var rev = try store.commit(arena, head);
    var blob_id = (try store.fileOid(rev.tree, path)) orelse return error.Unsupported;
    {
        const raw = try store.read(blob_id, "blob", editor.max_bytes + 32);
        defer a.free(raw);
        if (!std.mem.eql(u8, git.payload(raw), current)) return error.Unsupported;
    }
    result.path = try arena.dupe(u8, path);
    result.digest = editor.digest(current);
    result.head = head;
    var rows: std.ArrayList(contract.GitHistory.Commit) = .empty;
    defer result.commits = rows.items;
    const lines = try arena.alloc(?usize, current_count);
    @memset(lines, null);
    result.lines = lines;
    if (current_count == 0) return;

    const active = try a.alloc(?usize, current_count);
    defer a.free(active);
    for (active, 0..) |*slot, index| slot.* = index;
    var remaining = current_count;
    var owned: ?[]u8 = null;
    defer if (owned) |raw| a.free(raw);
    var text = current;
    var work: usize = max_diff_work;
    for (0..max_revisions) |_| {
        try objects.check(store.cancel);
        const index = rows.items.len;
        try rows.append(arena, rev.row);
        const parents = rev.row.parents;
        // ponytail: don't guess how to combine attribution from multiple parents.
        // A DAG blame pass would be needed to continue through a merge.
        if (parents.len > 1) break;
        const parent = if (parents.len == 1) try store.commit(arena, parents[0]) else null;
        const previous = if (parent) |p|
            if (std.mem.eql(u8, &p.tree, &rev.tree)) blob_id else try store.fileOid(p.tree, path)
        else
            null;
        if (previous == null) {
            // A missing predecessor path may be a rename or copy. Without
            // scanning other paths, only a root commit is a proven origin.
            if (parent != null) break;
            for (active, lines) |slot, *line| if (slot != null) {
                line.* = index;
            };
            remaining = 0;
            break;
        }
        if (!std.mem.eql(u8, &previous.?, &blob_id)) {
            const raw = try store.read(previous.?, "blob", editor.max_bytes + 32);
            errdefer a.free(raw);
            const older = git.payload(raw);
            const older_count = git.textLines(older) orelse return error.Unsupported;
            if (older_count > max_lines or older.len > editor.max_bytes) return error.TooLarge;
            const map = try alignLines(a, store.cancel, older, older_count, text, &work);
            defer a.free(map);
            for (active, lines) |*slot, *line| {
                const offset = slot.* orelse continue;
                switch (map[offset]) {
                    .before => |old| slot.* = old,
                    .introduced => {
                        slot.* = null;
                        line.* = index;
                        remaining -= 1;
                    },
                    .ambiguous => {
                        slot.* = null;
                        remaining -= 1;
                        result.status = .partial;
                    },
                }
            }
            if (owned) |old| a.free(old);
            owned = raw;
            text = older;
            blob_id = previous.?;
        }
        if (remaining == 0) break;
        rev = parent.?;
    }
    if (remaining != 0) result.status = .partial;
}

const Match = union(enum) { before: usize, introduced, ambiguous };

fn splitLines(a: Allocator, text: []const u8, count: usize) Error![][]const u8 {
    const lines = try a.alloc([]const u8, count);
    var pos: usize = 0;
    for (lines) |*line| {
        const end = if (std.mem.indexOfScalarPos(u8, text, pos, '\n')) |nl| nl + 1 else text.len;
        line.* = text[pos..end];
        pos = end;
    }
    return lines;
}

/// Map only lines preserved at the same alignment point in every maximal line
/// matching. A line absent from the prior blob was introduced; ambiguous equal
/// lines are unresolved rather than blamed on a guessed commit.
fn alignLines(a: Allocator, cancel: objects.Cancel, older: []const u8, older_count: usize, newer: []const u8, work: *usize) Error![]Match {
    const newer_count = git.textLines(newer) orelse unreachable;
    const stride = older_count + 1;
    const cells = stride * (newer_count + 1);
    if (cells > work.*) return error.TooLarge;
    work.* -= cells;
    const old = try splitLines(a, older, older_count);
    defer a.free(old);
    const new = try splitLines(a, newer, newer_count);
    defer a.free(new);
    // Intern exact line bytes once; repeated line comparisons are bounded integer work.
    var ids: std.StringHashMapUnmanaged(u16) = .empty;
    defer ids.deinit(a);
    const old_ids = try a.alloc(u16, old.len);
    defer a.free(old_ids);
    for (old, old_ids, 1..) |line, *id, i| {
        const entry = try ids.getOrPut(a, line);
        if (!entry.found_existing) entry.value_ptr.* = @intCast(i);
        id.* = entry.value_ptr.*;
    }
    const new_ids = try a.alloc(u16, new.len);
    defer a.free(new_ids);
    for (new, new_ids) |line, *id| id.* = ids.get(line) orelse 0;
    const prefix = try a.alloc(u16, cells);
    defer a.free(prefix);
    @memset(prefix[0..stride], 0);
    for (new_ids, 0..) |id, i| {
        try objects.check(cancel);
        const prev = prefix[i * stride ..][0..stride];
        const row = prefix[(i + 1) * stride ..][0..stride];
        row[0] = 0;
        for (old_ids, 0..) |old_id, j| {
            row[j + 1] = if (id == old_id) prev[j] + 1 else @max(prev[j + 1], row[j]);
        }
    }
    const best = prefix[cells - 1];
    const suffix = try a.alloc(u16, stride);
    defer a.free(suffix);
    @memset(suffix, 0);
    const out = try a.alloc(Match, new.len);
    errdefer a.free(out);
    var i = new.len;
    while (i != 0) {
        i -= 1;
        try objects.check(cancel);
        const id = new_ids[i];
        if (id == 0) {
            out[i] = .introduced;
            continue;
        }
        const prev = prefix[i * stride ..][0..stride];
        var skip = prev[old.len] == best;
        var hit: ?usize = null;
        var diagonal: u16 = 0;
        var j = old.len;
        while (j != 0) {
            j -= 1;
            const prior = suffix[j];
            if (prev[j] + prior == best) skip = true;
            if (id == old_ids[j]) {
                if (prev[j] + 1 + diagonal == best) {
                    if (hit != null) skip = true;
                    hit = j;
                }
                suffix[j] = diagonal + 1;
            } else suffix[j] = @max(prior, suffix[j + 1]);
            diagonal = prior;
        }
        out[i] = if (!skip and hit != null) .{ .before = hit.? } else .ambiguous;
    }
    return out;
}

test "Git blame preserves shifted lines without guessing repeated attribution" {
    var work: usize = max_diff_work;
    const a = std.testing.allocator;
    const mapped = try alignLines(a, null, "a\nb\n", 2, "x\na\nb\ny\n", &work);
    defer a.free(mapped);
    try std.testing.expect(mapped[0] == .introduced and mapped[1].before == 0 and mapped[2].before == 1 and mapped[3] == .introduced);
    const repeated = try alignLines(a, null, "a\n", 1, "a\na\n", &work);
    defer a.free(repeated);
    try std.testing.expect(repeated[0] == .ambiguous and repeated[1] == .ambiguous);
    const no_final_newline = try alignLines(a, null, "a\n", 1, "a", &work);
    defer a.free(no_final_newline);
    try std.testing.expect(no_final_newline[0] == .introduced);
}
