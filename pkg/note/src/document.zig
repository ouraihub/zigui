//! Synchronous, single-owner source edits. No preedit, layout or file state.
const std = @import("std");
const position = @import("position.zig");
const Range = position.Range;
const formula = @import("inline_formula.zig");
const Allocator = std.mem.Allocator;

pub const Selection = struct {
    anchor: usize,
    caret: usize,

    fn range(s: Selection) Range {
        return .between(s.anchor, s.caret);
    }
};

/// The host assigns a fresh generation when reopening a document ID.
pub const Identity = struct { id: u64, generation: u64 };
pub const Target = struct {
    identity: Identity,
    revision: u64,
    selection: Selection,
};

const Change = struct {
    at: usize,
    removed: []const u8,
    inserted: []const u8,
    before: Selection,
    after: Selection,

    fn size(ch: Change) usize {
        return ch.removed.len + ch.inserted.len;
    }

    fn free(ch: Change, allocator: Allocator) void {
        allocator.free(ch.removed);
        allocator.free(ch.inserted);
    }
};

pub const Document = struct {
    allocator: Allocator,
    source: std.ArrayList(u8) = .empty,
    current: Target = .{
        .identity = .{ .id = 0, .generation = 0 },
        .revision = 0,
        .selection = .{ .anchor = 0, .caret = 0 },
    },
    history: std.ArrayList(Change) = .empty,
    index: usize = 0,
    history_bytes: usize = 0,

    pub const max_text_bytes = 16 * 1024 * 1024;
    const max_changes = 128;
    const max_history_bytes = 4 * 1024 * 1024;

    /// Copies source. The caller must deinit the document before releasing allocator.
    pub fn init(allocator: Allocator, identity: Identity, source: []const u8) !Document {
        if (source.len > max_text_bytes) return error.DocumentTooLarge;
        if (!std.unicode.utf8ValidateSlice(source)) return error.InvalidUtf8;
        return .{
            .allocator = allocator,
            .source = .fromOwnedSlice(try allocator.dupe(u8, source)),
            .current = .{
                .identity = identity,
                .revision = 0,
                .selection = .{ .anchor = 0, .caret = 0 },
            },
        };
    }

    pub fn deinit(d: *Document) void {
        for (d.history.items) |change| change.free(d.allocator);
        d.history.deinit(d.allocator);
        d.source.deinit(d.allocator);
        d.* = undefined;
    }

    /// Borrowed until the next content change or deinit.
    pub fn text(d: *const Document) []const u8 {
        return d.source.items;
    }

    pub fn target(d: *const Document) Target {
        return d.current;
    }

    pub fn select(d: *Document, selection: Selection) !void {
        if (!selection.range().valid(d.text())) return error.InvalidRange;
        d.current.selection = selection;
    }

    fn checkedRange(d: *const Document, expected: Target) !Range {
        if (!std.meta.eql(d.current, expected)) return error.StaleTarget;
        return expected.selection.range();
    }

    /// Replace the captured selection with committed input. Null means no content change.
    pub fn typeText(d: *Document, expected: Target, input: []const u8) !?Selection {
        const r = try d.checkedRange(expected);
        const at = r.start +| input.len;
        return d.replace(expected, r, input, .{ .anchor = at, .caret = at });
    }

    /// Apply an edit plan against its captured document, revision and selection.
    /// The replacement may borrow the document. Null means unchanged bytes.
    pub fn replace(d: *Document, expected: Target, r: Range, input: []const u8, after: Selection) !?Selection {
        _ = try d.checkedRange(expected);
        const old = d.text();
        if (!r.valid(old)) return error.InvalidRange;
        if (input.len > d.available(r)) return error.DocumentTooLarge;
        if (!std.unicode.utf8ValidateSlice(input)) return error.InvalidUtf8;
        if (std.mem.eql(u8, old[r.start..r.end], input)) return null;
        if (!editedBoundary(old, r, input, after.anchor) or !editedBoundary(old, r, input, after.caret))
            return error.InvalidRange;
        return try d.commit(r, try d.allocator.dupe(u8, input), after);
    }

    fn editedBoundary(old: []const u8, r: Range, input: []const u8, at: usize) bool {
        const end = r.start + input.len;
        const len = end + old.len - r.end;
        if (at >= len) return at == len;
        const byte = editedByte(old, r, input, at);
        return byte & 0xc0 != 0x80 and
            !(at > 0 and byte == '\n' and editedByte(old, r, input, at - 1) == '\r');
    }

    fn editedByte(old: []const u8, r: Range, input: []const u8, at: usize) u8 {
        if (at < r.start) return old[at];
        const offset = at - r.start;
        return if (offset < input.len) input[offset] else old[r.end + (offset - input.len)];
    }

    /// Use the same inline plan as the editor. Empty and unchanged formulas are no-ops.
    pub fn replaceInlineFormula(d: *Document, expected: Target, input: []const u8) !?Selection {
        const r = try d.checkedRange(expected);
        if (input.len > max_text_bytes) return error.DocumentTooLarge;
        if (!std.unicode.utf8ValidateSlice(input)) return error.InvalidUtf8;
        const edit = (try formula.plan(d.allocator, d.text(), r.start, r.end, input)) orelse
            return null;
        const range = Range{ .start = edit.from, .end = edit.to };
        defer d.allocator.free(edit.text);
        return d.replace(expected, range, edit.text, .{ .anchor = edit.start, .caret = edit.end });
    }

    fn available(d: *const Document, r: Range) usize {
        return max_text_bytes - (d.source.items.len - (r.end - r.start));
    }

    /// Consumes inserted even on failure. Reserve everything before dropping any redo.
    fn commit(d: *Document, r: Range, inserted: []const u8, after: Selection) !Selection {
        errdefer d.allocator.free(inserted);
        const removed = try d.allocator.dupe(u8, d.text()[r.start..r.end]);
        errdefer d.allocator.free(removed);
        const change = Change{
            .at = r.start,
            .removed = removed,
            .inserted = inserted,
            .before = d.current.selection,
            .after = after,
        };
        try d.history.ensureTotalCapacity(d.allocator, @min(d.index + 1, max_changes));
        try d.source.ensureTotalCapacity(d.allocator, d.source.items.len - removed.len + inserted.len);

        while (d.history.items.len > d.index) d.drop(d.history.pop().?);
        // As in the live editor, keep at least the newest edit even if it alone exceeds budget.
        while (d.index > 0 and
            (d.index >= max_changes or d.history_bytes + change.size() > max_history_bytes))
        {
            d.drop(d.history.orderedRemove(0));
            d.index -= 1;
        }
        d.history.appendAssumeCapacity(change);
        d.history_bytes += change.size();
        return d.redo().?;
    }

    fn drop(d: *Document, change: Change) void {
        d.history_bytes -= change.size();
        change.free(d.allocator);
    }

    // Source capacity never shrinks: both directions can replay without allocating.
    pub fn undo(d: *Document) ?Selection {
        if (d.index == 0) return null;
        d.index -= 1;
        const ch = d.history.items[d.index];
        d.source.replaceRangeAssumeCapacity(ch.at, ch.inserted.len, ch.removed);
        d.current.selection = ch.before;
        d.current.revision += 1;
        return ch.before;
    }

    pub fn redo(d: *Document) ?Selection {
        if (d.index == d.history.items.len) return null;
        const ch = d.history.items[d.index];
        d.source.replaceRangeAssumeCapacity(ch.at, ch.removed.len, ch.inserted);
        d.current.selection = ch.after;
        d.current.revision += 1;
        d.index += 1;
        return ch.after;
    }
};
