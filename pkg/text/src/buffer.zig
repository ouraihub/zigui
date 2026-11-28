//! Transactional text buffer with bias-aware anchors and caller-owned history.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Rope = @import("rope.zig").Rope;
const RopeError = @import("rope.zig").Error;

pub const Bias = @import("sum_tree.zig").Bias;
pub const Error = RopeError;
pub const Anchor = struct { timestamp: u64, offset: usize, bias: Bias = .right };
pub const Range = struct { start: usize, end: usize };

/// A UTF-8 buffer. All methods are UI-thread-only; slices returned by `text`
/// remain borrowed until the next mutation.
pub const Buffer = struct {
    allocator: Allocator,
    rope: Rope,
    revision: u64 = 0,
    undo_stack: std.ArrayList(Transaction) = .empty,
    redo_stack: std.ArrayList(Transaction) = .empty,
    active: ?std.ArrayList(Op) = null,
    deltas: std.ArrayList(Delta) = .empty,

    const Op = struct { start: usize, removed: []u8, inserted: []u8 };
    const Transaction = struct { ops: std.ArrayList(Op) };
    const Delta = struct { timestamp: u64, start: usize, old_len: usize, new_len: usize };

    pub fn init(allocator: Allocator) Buffer {
        return .{ .allocator = allocator, .rope = Rope.init(allocator) };
    }

    pub fn fromSlice(allocator: Allocator, value: []const u8) Error!Buffer {
        var result = init(allocator);
        errdefer result.deinit();
        result.rope = try Rope.fromSlice(allocator, value);
        return result;
    }

    pub fn deinit(self: *Buffer) void {
        self.rope.deinit();
        self.freeTransactions(&self.undo_stack);
        self.freeTransactions(&self.redo_stack);
        if (self.active) |*ops| self.freeOps(ops);
        self.undo_stack.deinit(self.allocator);
        self.redo_stack.deinit(self.allocator);
        self.deltas.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn text(self: *const Buffer) []const u8 {
        return self.rope.bytes();
    }
    pub fn len(self: *const Buffer) usize {
        return self.rope.len();
    }
    pub fn anchor(self: *const Buffer, offset: usize, bias: Bias) Error!Anchor {
        if (!boundary(self.text(), offset)) return error.InvalidOffset;
        return .{ .timestamp = self.revision, .offset = offset, .bias = bias };
    }

    pub fn resolve(self: *const Buffer, value: Anchor) usize {
        var offset = value.offset;
        for (self.deltas.items) |delta| {
            if (delta.timestamp <= value.timestamp) continue;
            if (offset < delta.start) continue;
            const relative = offset - delta.start;
            if (relative > 0 and relative >= delta.old_len) {
                offset = delta.start + delta.new_len + (relative - delta.old_len);
            } else {
                offset = delta.start + if (value.bias == .right) delta.new_len else 0;
            }
        }
        return @min(offset, self.len());
    }

    pub fn beginTransaction(self: *Buffer) Error!void {
        if (self.active != null) return error.InvalidRange;
        self.active = .empty;
    }

    pub fn endTransaction(self: *Buffer) Allocator.Error!void {
        if (self.active) |*ops| {
            if (ops.items.len != 0) {
                try self.undo_stack.append(self.allocator, .{ .ops = ops.* });
                self.active = null;
                self.clearTransactions(&self.redo_stack);
            } else {
                ops.deinit(self.allocator);
                self.active = null;
            }
        }
    }

    /// Replaces a byte range and records it in the current transaction (or one
    /// implicit transaction when no transaction is open).
    pub fn replace(self: *Buffer, range: Range, inserted: []const u8) Error!void {
        if (!std.unicode.utf8ValidateSlice(inserted)) return error.InvalidUtf8;
        const removed = try self.rope.slice(range.start, range.end);
        errdefer self.allocator.free(removed);
        const copy = try self.allocator.dupe(u8, inserted);
        errdefer self.allocator.free(copy);
        const op: Op = .{ .start = range.start, .removed = removed, .inserted = copy };
        var implicit: std.ArrayList(Op) = .empty;
        errdefer implicit.deinit(self.allocator);
        const ops = if (self.active) |*active| active else &implicit;
        if (self.active == null) try self.undo_stack.ensureUnusedCapacity(self.allocator, 1);
        try ops.ensureUnusedCapacity(self.allocator, 1);
        try self.deltas.ensureUnusedCapacity(self.allocator, 1);
        try apply(&self.rope, op, false);
        self.record(op, false);
        ops.appendAssumeCapacity(op);
        if (self.active == null) {
            self.undo_stack.appendAssumeCapacity(.{ .ops = implicit });
            self.clearTransactions(&self.redo_stack);
        }
    }

    pub fn undo(self: *Buffer) Error!bool {
        if (self.active) |*ops| {
            if (ops.items.len != 0) {
                try self.redo_stack.ensureUnusedCapacity(self.allocator, 1);
                try self.replay(ops.items, true);
                self.clearTransactions(&self.redo_stack);
                self.redo_stack.appendAssumeCapacity(.{ .ops = ops.* });
                self.active = null;
                return true;
            }
        }
        if (self.undo_stack.items.len == 0) return false;
        const tx = self.undo_stack.items[self.undo_stack.items.len - 1];
        try self.redo_stack.ensureUnusedCapacity(self.allocator, 1);
        try self.replay(tx.ops.items, true);
        self.redo_stack.appendAssumeCapacity(self.undo_stack.pop().?);
        return true;
    }

    pub fn redo(self: *Buffer) Error!bool {
        if (self.active != null or self.redo_stack.items.len == 0) return false;
        const tx = self.redo_stack.items[self.redo_stack.items.len - 1];
        try self.undo_stack.ensureUnusedCapacity(self.allocator, 1);
        try self.replay(tx.ops.items, false);
        self.undo_stack.appendAssumeCapacity(self.redo_stack.pop().?);
        return true;
    }

    // Allocate and apply all edits before publishing either text or anchor deltas.
    fn replay(self: *Buffer, ops: []const Op, inverse: bool) Error!void {
        try self.deltas.ensureUnusedCapacity(self.allocator, ops.len);
        var staged = try self.rope.clone();
        errdefer staged.deinit();
        for (0..ops.len) |i| {
            try apply(&staged, ops[if (inverse) ops.len - 1 - i else i], inverse);
        }
        self.rope.deinit();
        self.rope = staged;
        for (0..ops.len) |i| self.record(ops[if (inverse) ops.len - 1 - i else i], inverse);
    }

    fn apply(rope: *Rope, op: Op, inverse: bool) Error!void {
        const old = if (inverse) op.inserted else op.removed;
        const replacement = if (inverse) op.removed else op.inserted;
        try rope.replace(op.start, op.start + old.len, replacement);
    }

    fn record(self: *Buffer, op: Op, inverse: bool) void {
        self.revision +%= 1;
        self.deltas.appendAssumeCapacity(.{
            .timestamp = self.revision,
            .start = op.start,
            .old_len = if (inverse) op.inserted.len else op.removed.len,
            .new_len = if (inverse) op.removed.len else op.inserted.len,
        });
    }

    fn freeOps(self: *Buffer, ops: *std.ArrayList(Op)) void {
        for (ops.items) |op| {
            self.allocator.free(op.removed);
            self.allocator.free(op.inserted);
        }
        ops.deinit(self.allocator);
    }
    fn freeTransactions(self: *Buffer, stack: *std.ArrayList(Transaction)) void {
        for (stack.items) |*tx| self.freeOps(&tx.ops);
    }
    fn clearTransactions(self: *Buffer, stack: *std.ArrayList(Transaction)) void {
        self.freeTransactions(stack);
        stack.clearRetainingCapacity();
    }
};

fn boundary(text: []const u8, offset: usize) bool {
    return offset == text.len or (offset < text.len and text[offset] & 0xc0 != 0x80);
}

test "buffer anchors and transaction undo redo" {
    var b = try Buffer.fromSlice(std.testing.allocator, "abc");
    defer b.deinit();
    const left = try b.anchor(1, .left);
    const right = try b.anchor(1, .right);
    try b.beginTransaction();
    try b.replace(.{ .start = 1, .end = 1 }, "XY");
    try b.endTransaction();
    try std.testing.expectEqualStrings("aXYbc", b.text());
    try std.testing.expectEqual(@as(usize, 1), b.resolve(left));
    try std.testing.expectEqual(@as(usize, 3), b.resolve(right));
    try std.testing.expect(try b.undo());
    try std.testing.expectEqualStrings("abc", b.text());
    try std.testing.expect(try b.redo());
    try std.testing.expectEqualStrings("aXYbc", b.text());
}

test "failed edits and grouped history replay do not publish partial changes" {
    const Cases = struct {
        fn run(allocator: Allocator) !void {
            var b = try Buffer.fromSlice(allocator, "abc");
            defer b.deinit();
            const left = try b.anchor(1, .left);
            const right = try b.anchor(1, .right);
            try b.beginTransaction();
            b.replace(.{ .start = 1, .end = 2 }, "世界") catch |err| {
                try std.testing.expectEqualStrings("abc", b.text());
                try std.testing.expectEqual(@as(usize, 1), b.resolve(right));
                return err;
            };
            try std.testing.expectEqual(@as(usize, 1), b.resolve(left));
            try std.testing.expectEqual(@as(usize, 7), b.resolve(right));
            try std.testing.expectError(error.InvalidOffset, b.anchor(2, .left));
            try b.replace(.{ .start = 0, .end = 1 }, "😀");
            try b.endTransaction();
            const revision = b.revision;
            const undone = b.undo() catch |err| {
                try std.testing.expectEqualStrings("😀世界c", b.text());
                try std.testing.expectEqual(revision, b.revision);
                try std.testing.expectEqual(@as(usize, 1), b.undo_stack.items.len);
                return err;
            };
            try std.testing.expect(undone);
            try std.testing.expectEqualStrings("abc", b.text());
            const redone = b.redo() catch |err| {
                try std.testing.expectEqualStrings("abc", b.text());
                try std.testing.expectEqual(@as(usize, 1), b.redo_stack.items.len);
                return err;
            };
            try std.testing.expect(redone);
            try std.testing.expectEqualStrings("😀世界c", b.text());
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Cases.run, .{});
}
