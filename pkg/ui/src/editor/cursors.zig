const std = @import("std");
const editor = @import("../text/edit_buffer.zig");
const visual = @import("view/visual.zig");
const grapheme = @import("../text/grapheme.zig");
const Range = editor.Range;

pub const SelectionCommand = enum { all, line, clear };

pub const Cursor = struct {
    anchor: usize = 0,
    caret: usize = 0,
    upstream: bool = false,
    preferred_x: ?f32 = null,

    pub fn range(cur: Cursor) Range {
        return .{ .start = @min(cur.anchor, cur.caret), .end = @max(cur.anchor, cur.caret) };
    }

    pub fn move(cur: *Cursor, to: usize, extend: bool) void {
        cur.caret = to;
        cur.upstream = false;
        if (!extend) cur.anchor = to;
    }

    pub fn visualCaret(cur: Cursor) visual.Caret {
        return .{ .at = cur.caret, .upstream = cur.upstream };
    }
};

pub const Cursors = struct {
    items: [editor.max_cursors]Cursor = undefined,
    len: usize = 1,

    pub fn primary(s: *Cursors) *Cursor {
        return &s.items[0];
    }

    pub fn slice(s: *Cursors) []Cursor {
        return s.items[0..s.len];
    }

    pub fn reset(s: *Cursors, at: usize) void {
        s.len = 1;
        s.items[0] = .{ .anchor = at, .caret = at };
    }

    pub fn select(s: *Cursors, text: []const u8, command: SelectionCommand) void {
        const caret = s.primary().caret;
        const range: Range = switch (command) {
            .all => .{ .start = 0, .end = text.len },
            .clear => .{ .start = caret, .end = caret },
            .line => .{
                .start = if (std.mem.lastIndexOfScalar(u8, text[0..caret], '\n')) |i| i + 1 else 0,
                .end = if (std.mem.indexOfScalarPos(u8, text, caret, '\n')) |i| i + 1 else text.len,
            },
        };
        s.reset(range.start);
        s.primary().move(range.end, true);
    }

    pub fn toggle(s: *Cursors, hit: visual.Caret) void {
        for (s.slice(), 0..) |cur, i| {
            const r = cur.range();
            if (hit.at >= r.start and hit.at <= r.end) {
                if (i != 0) s.remove(i);
                return;
            }
        }
        if (s.len == s.items.len) return;
        s.items[s.len] = .{ .anchor = hit.at, .caret = hit.at, .upstream = hit.upstream };
        s.len += 1;
    }

    pub fn coalesce(s: *Cursors) void {
        var i: usize = 0;
        while (i < s.len) : (i += 1) {
            var j = i + 1;
            while (j < s.len) {
                const left = s.items[i].range();
                const right = s.items[j].range();
                const intersection = @min(left.end, right.end);
                const lower = @max(left.start, right.start);
                if (intersection < lower or (intersection == lower and left.start != left.end and right.start != right.end)) {
                    j += 1;
                    continue;
                }
                const start = @min(left.start, right.start);
                const end = @max(left.end, right.end);
                if (start != left.start or end != left.end) {
                    const backward = s.items[i].caret < s.items[i].anchor;
                    s.items[i] = if (backward) .{ .anchor = end, .caret = start } else .{ .anchor = start, .caret = end };
                    // The union may now intersect a range skipped above.
                    s.remove(j);
                    j = i + 1;
                } else s.remove(j);
            }
        }
    }

    fn remove(s: *Cursors, i: usize) void {
        std.mem.copyForwards(Cursor, s.items[i .. s.len - 1], s.items[i + 1 .. s.len]);
        s.len -= 1;
    }

    pub fn restore(s: *Cursors, ranges: []const Range, multi: bool) void {
        s.len = if (multi) ranges.len else 1;
        for (s.slice(), ranges[0..s.len]) |*cur, r| cur.* = .{ .anchor = r.start, .caret = r.end };
    }

    /// Ranges are in cursor order (primary first); resulting positions retain that order.
    pub fn replace(s: *Cursors, value: *editor.EditBuffer, ranges: []const Range, src: []const u8, clusters: bool) editor.Error!void {
        if (ranges.len == 1) {
            const r = ranges[0];
            const cur = s.items[0];
            try value.replace(r, src, .{ .start = cur.anchor, .end = cur.caret });
            const at = r.start + src.len;
            s.reset(if (clusters) grapheme.ceil(value.text(), at) else at);
            return;
        }
        var ordered: [editor.max_cursors]Range = undefined;
        @memcpy(ordered[0..ranges.len], ranges);
        std.mem.sortUnstable(Range, ordered[0..ranges.len], {}, struct {
            fn lessThan(_: void, lhs: Range, rhs: Range) bool {
                return lhs.start < rhs.start or (lhs.start == rhs.start and lhs.end < rhs.end);
            }
        }.lessThan);
        var n: usize = 0;
        for (ordered[0..ranges.len]) |r| {
            if (n > 0 and (r.start < ordered[n - 1].end or r.start == ordered[n - 1].start))
                ordered[n - 1].end = @max(ordered[n - 1].end, r.end)
            else {
                ordered[n] = r;
                n += 1;
            }
        }
        var saved: [editor.max_cursors]Range = undefined;
        for (s.slice(), 0..) |cur, i| saved[i] = .{ .start = cur.anchor, .end = cur.caret };
        try value.replaceMany(ordered[0..n], src, saved[0..s.len]);
        var positions: [editor.max_cursors]usize = undefined;
        var removed: usize = 0;
        var added: usize = 0;
        for (ordered[0..n], 0..) |r, i| {
            removed += r.end - r.start;
            added += src.len;
            positions[i] = grapheme.ceil(value.text(), r.end - removed + added);
        }
        for (s.slice(), ranges) |*cur, r| {
            for (ordered[0..n], positions[0..n]) |union_range, at| {
                if (r.start >= union_range.start and r.end <= union_range.end) {
                    if (r.start == r.end and r.start == union_range.end and union_range.start != r.start and src.len != 0) continue;
                    cur.* = .{ .anchor = at, .caret = at };
                    break;
                }
            }
        }
        s.coalesce();
    }
};
