//! Caller-owned UTF-8 value and bounded undo history for text fields.
const std = @import("std");
const Allocator = std.mem.Allocator;
pub const Range = struct { start: usize, end: usize };
pub const Error = Allocator.Error || error{ InvalidUtf8, InvalidRange, TooLarge };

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

    const Undo = struct { range: Range, removed: []u8, selection: Range };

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
        if (self.history_len == self.history.len) {
            self.allocator.free(self.history[self.history_start].removed);
            self.history_start = (self.history_start + 1) % self.history.len;
            self.history_len -= 1;
        }
        const index = (self.history_start + self.history_len) % self.history.len;
        self.history[index] = .{
            .range = .{ .start = range.start, .end = range.start + insert.len },
            .removed = removed,
            .selection = selection,
        };
        self.history_len += 1;
        self.revision +%= 1;
    }

    /// Restores the previous edit and returns its original selection, or null if empty.
    pub fn undo(self: *EditBuffer) Allocator.Error!?Range {
        if (self.history_len == 0) return null;
        const index = (self.history_start + self.history_len - 1) % self.history.len;
        const edit = self.history[index];
        try self.data.replaceRange(
            self.allocator,
            edit.range.start,
            edit.range.end - edit.range.start,
            edit.removed,
        );
        self.allocator.free(edit.removed);
        self.history_len -= 1;
        self.revision +%= 1;
        return edit.selection;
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
        if (!std.unicode.utf8ValidateSlice(insert) or
            (self.reject_nul and std.mem.indexOfScalar(u8, insert, 0) != null)) return error.InvalidUtf8;
    }

    fn clearHistory(self: *EditBuffer) void {
        for (0..self.history_len) |i| {
            self.allocator.free(self.history[(self.history_start + i) % self.history.len].removed);
        }
        self.history_len = 0;
        self.history_start = 0;
    }
};

fn boundary(text: []const u8, i: usize) bool {
    return i == text.len or (i < text.len and text[i] & 0xc0 != 0x80);
}
