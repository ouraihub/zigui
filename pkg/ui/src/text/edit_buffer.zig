//! Caller-owned UTF-8 value and bounded undo history for text fields.
const std = @import("std");
const Allocator = std.mem.Allocator;
pub const Range = struct { start: usize, end: usize };
pub const Error = Allocator.Error || error{ InvalidUtf8, InvalidRange, TooLarge };
pub const Replacement = struct { range: Range, text: []const u8 };

pub const max_cursors = 32;
pub const Selections = struct {
    items: [max_cursors]Range = undefined,
    len: usize = 0,

    fn fromSlice(ranges: []const Range) Selections {
        var result: Selections = .{ .len = ranges.len };
        @memcpy(result.items[0..ranges.len], ranges);
        return result;
    }

    pub fn slice(self: *const Selections) []const Range {
        return self.items[0..self.len];
    }
};
const Part = struct { before: Range, after: Range, removed_at: usize, edit_index: usize };
const Batch = struct { parts: []Part, selections: []Range };

pub const EditBuffer = struct {
    allocator: Allocator,
    data: std.ArrayList(u8) = .empty,
    history: [32]Undo = undefined,
    history_start: usize = 0,
    history_len: usize = 0,
    revision: u64 = 0,
    max_bytes: usize = std.math.maxInt(usize),
    reject_nul: bool = false,
    /// Account for a carriage return per newline in a CRLF-backed value.
    crlf_budget: bool = false,

    const Undo = struct { range: Range, removed: []u8, selection: Range, batch: ?Batch = null };

    /// Creates an empty field value. Keep it on the UI thread and do not copy it after use.
    pub fn init(allocator: Allocator) EditBuffer {
        return .{ .allocator = allocator };
    }

    /// Releases the value and its undo history.
    pub fn deinit(self: *EditBuffer) void {
        self.clearHistory();
        self.data.deinit(self.allocator);
        self.* = undefined;
    }

    /// Borrows the committed value until its next mutation.
    pub fn text(self: *const EditBuffer) []const u8 {
        return self.data.items;
    }

    /// Replaces the value from the host and resets undo. Failure preserves the old value.
    /// `value` must not alias the current buffer.
    pub fn setText(self: *EditBuffer, value: []const u8) Error!void {
        try self.check(.{ .start = 0, .end = self.data.items.len }, value);
        try self.data.replaceRange(self.allocator, 0, self.data.items.len, value);
        self.clearHistory();
        self.revision +%= 1;
    }

    /// Replaces a UTF-8 byte range and records its inverse, retaining at most 32 edits.
    /// The insertion must not alias the buffer. Selection endpoints may be reversed.
    pub fn replace(self: *EditBuffer, range: Range, insert: []const u8, selection: Range) Error!void {
        try self.check(range, insert);
        if (std.mem.eql(u8, self.text()[range.start..range.end], insert)) return;
        const removed = try self.allocator.dupe(u8, self.text()[range.start..range.end]);
        errdefer self.allocator.free(removed);
        try self.data.replaceRange(self.allocator, range.start, range.end - range.start, insert);
        self.record(.{
            .range = .{ .start = range.start, .end = range.start + insert.len },
            .removed = removed,
            .selection = selection,
        });
    }

    /// Applies the same insertion at sorted, non-overlapping UTF-8 ranges as one edit.
    /// Neither insertion nor offsets may alias the buffer. The first selection is primary.
    pub fn replaceMany(self: *EditBuffer, ranges: []const Range, insert: []const u8, selections: []const Range) Error!void {
        if (ranges.len > max_cursors) return error.InvalidRange;
        var edits: [max_cursors]Replacement = undefined;
        for (ranges, edits[0..ranges.len]) |range, *item| item.* = .{ .range = range, .text = insert };
        try self.replaceEach(edits[0..ranges.len], selections);
    }

    /// Applies sorted, disjoint replacements as one edit. Insertions must not alias the buffer.
    pub fn replaceEach(self: *EditBuffer, edits: []const Replacement, selections: []const Range) Error!void {
        if (edits.len == 0 or selections.len == 0 or selections.len > max_cursors) return error.InvalidRange;
        const old = self.text();
        var local: [max_cursors]Part = undefined;
        const storage = if (edits.len <= local.len) local[0..edits.len] else try self.allocator.alloc(Part, edits.len);
        defer if (edits.len > local.len) self.allocator.free(storage);
        var end: usize = 0;
        var removed_len: usize = 0;
        var added_len: usize = 0;
        var kept_lfs: usize = 0;
        var inserted_lfs: usize = 0;
        var count: usize = 0;
        for (edits, 0..) |item, index| {
            const r = item.range;
            const insert = item.text;
            try self.checkInsert(insert);
            if (r.start < end or r.start > r.end or !boundary(old, r.start) or !boundary(old, r.end))
                return error.InvalidRange;
            if (self.crlf_budget) kept_lfs += std.mem.count(u8, old[end..r.start], "\n");
            end = r.end;
            if (std.mem.eql(u8, old[r.start..r.end], insert)) {
                if (self.crlf_budget) kept_lfs += std.mem.count(u8, insert, "\n");
                continue;
            }
            const start = std.math.add(usize, r.start - removed_len, added_len) catch return error.TooLarge;
            storage[count] = .{
                .before = r,
                .after = .{ .start = start, .end = std.math.add(usize, start, insert.len) catch return error.TooLarge },
                .removed_at = removed_len,
                .edit_index = index,
            };
            count += 1;
            removed_len += r.end - r.start;
            added_len = std.math.add(usize, added_len, insert.len) catch return error.TooLarge;
            if (self.crlf_budget) inserted_lfs += std.mem.count(u8, insert, "\n");
        }
        if (count == 0) return;
        const final_len = std.math.add(usize, old.len - removed_len, added_len) catch return error.TooLarge;
        if (final_len > self.max_bytes) return error.TooLarge;
        if (self.crlf_budget) {
            kept_lfs += std.mem.count(u8, old[end..], "\n");
            const extra = kept_lfs + inserted_lfs;
            if (extra > self.max_bytes - final_len) return error.TooLarge;
        }
        const a = self.allocator;
        const parts = try a.dupe(Part, storage[0..count]);
        errdefer a.free(parts);
        const saved = try a.dupe(Range, selections);
        errdefer a.free(saved);
        const removed = try a.alloc(u8, removed_len);
        errdefer a.free(removed);
        for (parts) |p| @memcpy(removed[p.removed_at..][0 .. p.before.end - p.before.start], old[p.before.start..p.before.end]);
        try self.applyBatch(parts, .{ .edits = edits }, final_len);
        self.record(.{ .range = undefined, .removed = removed, .selection = undefined, .batch = .{ .parts = parts, .selections = saved } });
    }

    // Compact the unchanged spans forward, then expand them backward in one reserved buffer.
    const BatchInput = union(enum) { edits: []const Replacement, undo: []const u8 };

    fn applyBatch(self: *EditBuffer, parts: []const Part, input: BatchInput, len: usize) Allocator.Error!void {
        const inverse = input == .undo;
        const old_len = self.text().len;
        try self.data.ensureTotalCapacity(self.allocator, len);
        self.data.items.len = @max(len, old_len);
        const buf = self.data.items;
        var read: usize = 0;
        var packed_len: usize = 0;
        for (parts) |p| {
            const from = if (inverse) p.after else p.before;
            const kept = from.start - read;
            std.mem.copyForwards(u8, buf[packed_len..][0..kept], buf[read..from.start]);
            packed_len += kept;
            read = from.end;
        }
        const tail = old_len - read;
        std.mem.copyForwards(u8, buf[packed_len..][0..tail], buf[read..old_len]);
        packed_len += tail;
        var write_at = len;
        var i = parts.len;
        while (i > 0) {
            i -= 1;
            const p = parts[i];
            const to = if (inverse) p.before else p.after;
            const kept = write_at - to.end;
            std.mem.copyBackwards(u8, buf[to.end..write_at], buf[packed_len - kept .. packed_len]);
            const insertion = if (inverse) input.undo[p.removed_at..][0 .. to.end - to.start] else input.edits[p.edit_index].text;
            @memcpy(buf[to.start..to.end], insertion);
            packed_len -= kept;
            write_at = to.start;
        }
        self.data.items.len = len;
    }

    fn record(self: *EditBuffer, edit: Undo) void {
        if (self.history_len == self.history.len) {
            self.freeUndo(self.history[self.history_start]);
            self.history_start = (self.history_start + 1) % self.history.len;
            self.history_len -= 1;
        }
        const index = (self.history_start + self.history_len) % self.history.len;
        self.history[index] = edit;
        self.history_len += 1;
        self.revision +%= 1;
    }

    /// Restores the previous edit and returns its original selection, or null if empty.
    pub fn undo(self: *EditBuffer) Allocator.Error!?Range {
        const selections = try self.undoSelections() orelse return null;
        return selections.items[0];
    }

    /// Restores all selections from the previous edit, primary first.
    pub fn undoSelections(self: *EditBuffer) Allocator.Error!?Selections {
        if (self.history_len == 0) return null;
        const index = (self.history_start + self.history_len - 1) % self.history.len;
        const edit = self.history[index];
        const selections = if (edit.batch) |b| blk: {
            var len = self.text().len;
            for (b.parts) |p| len -= p.after.end - p.after.start;
            try self.applyBatch(b.parts, .{ .undo = edit.removed }, len + edit.removed.len);
            break :blk Selections.fromSlice(b.selections);
        } else blk: {
            try self.data.replaceRange(self.allocator, edit.range.start, edit.range.end - edit.range.start, edit.removed);
            break :blk Selections.fromSlice(&.{edit.selection});
        };
        self.freeUndo(edit);
        self.history_len -= 1;
        self.revision +%= 1;
        return selections;
    }

    fn check(self: *const EditBuffer, range: Range, insert: []const u8) Error!void {
        if (range.start > range.end or !boundary(self.text(), range.start) or
            !boundary(self.text(), range.end)) return error.InvalidRange;
        const kept = self.text().len - (range.end - range.start);
        if (kept > self.max_bytes or insert.len > self.max_bytes - kept) return error.TooLarge;
        if (self.crlf_budget) {
            const extra = std.mem.count(u8, self.text()[0..range.start], "\n") +
                std.mem.count(u8, self.text()[range.end..], "\n") + std.mem.count(u8, insert, "\n");
            if (extra > self.max_bytes - kept - insert.len) return error.TooLarge;
        }
        try self.checkInsert(insert);
    }

    fn checkInsert(self: *const EditBuffer, insert: []const u8) Error!void {
        if (!std.unicode.utf8ValidateSlice(insert) or
            (self.reject_nul and std.mem.indexOfScalar(u8, insert, 0) != null)) return error.InvalidUtf8;
    }

    fn freeUndo(self: *const EditBuffer, edit: Undo) void {
        self.allocator.free(edit.removed);
        if (edit.batch) |b| {
            self.allocator.free(b.parts);
            self.allocator.free(b.selections);
        }
    }

    fn clearHistory(self: *EditBuffer) void {
        for (0..self.history_len) |i| {
            self.freeUndo(self.history[(self.history_start + i) % self.history.len]);
        }
        self.history_len = 0;
        self.history_start = 0;
    }
};

fn boundary(text: []const u8, i: usize) bool {
    return i == text.len or (i < text.len and text[i] & 0xc0 != 0x80);
}

test "batch revisions are atomic and undo mixed growth, shrink and no-ops" {
    const t = std.testing;
    var b: EditBuffer = .init(t.allocator);
    defer b.deinit();
    try b.setText("a😀bXYc\nz");
    const edits = [_]Range{ .{ .start = 1, .end = 5 }, .{ .start = 6, .end = 8 }, .{ .start = 11, .end = 11 } };
    const selections = [_]Range{ .{ .start = 11, .end = 11 }, .{ .start = 5, .end = 1 }, .{ .start = 6, .end = 8 } };
    b.crlf_budget = true;
    b.max_bytes = 11;
    const rev = b.revision;
    try t.expectError(error.TooLarge, b.replaceMany(&edits, "XY", &selections));
    try t.expectError(error.InvalidRange, b.replaceMany(&.{.{ .start = 2, .end = 5 }}, "X", &selections));
    try t.expectEqual(rev, b.revision);
    try t.expectEqualStrings("a😀bXYc\nz", b.text());
    b.max_bytes = 12;
    try b.replaceMany(&edits, "XY", &selections);
    try t.expectEqualStrings("aXYbXYc\nzXY", b.text());
    try t.expectEqual(rev + 1, b.revision);
    const restored = (try b.undoSelections()).?;
    try t.expectEqualSlices(Range, &selections, restored.slice());
    try t.expectEqualStrings("a😀bXYc\nz", b.text());
    try t.expectEqual(rev + 2, b.revision);
    try t.expectEqual(@as(?Range, null), try b.undo());
}
