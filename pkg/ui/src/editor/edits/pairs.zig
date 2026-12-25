//! Plans typed bracket edits without treating pasted or IME text as keystrokes.
const std = @import("std");
const editor = @import("../../text/edit_buffer.zig");
const Cursors = @import("../cursors.zig").Cursors;
const grapheme = @import("../../text/grapheme.zig");

pub const Options = struct { close: bool, surround: bool, skip_existing: bool };

pub fn typeByte(arena: std.mem.Allocator, value: *editor.EditBuffer, cursors: *Cursors, typed: []const u8, opts: Options, tracked: *?usize) editor.Error!bool {
    const ch = typed[0];
    const close: u8 = switch (ch) {
        '(' => ')',
        '[' => ']',
        '{' => '}',
        else => 0,
    };
    const old = value.text();
    var order: [editor.max_cursors]usize = undefined;
    const indexes = order[0..cursors.len];
    for (indexes, 0..) |*idx, i| idx.* = i;
    std.mem.sortUnstable(usize, indexes, cursors, struct {
        fn less(s: *Cursors, l: usize, r: usize) bool {
            return s.items[l].range().start < s.items[r].range().start;
        }
    }.less);
    var saved: [editor.max_cursors]editor.Range = undefined;
    var result: [editor.max_cursors]editor.Range = undefined;
    var edits: [editor.max_cursors]editor.Replacement = undefined;
    var n: usize = 0;
    var removed: usize = 0;
    var added: usize = 0;
    var special = false;
    var next_tracked = tracked.*;
    const pair = [2]u8{ ch, close };
    for (indexes) |i| {
        const cur = cursors.items[i];
        saved[i] = .{ .start = cur.anchor, .end = cur.caret };
        const r = cur.range();
        const start = r.start - removed + added;
        if (r.start == r.end and r.end < old.len and ch == old[r.end] and
            std.mem.indexOfScalar(u8, ")]}", ch) != null and (opts.skip_existing or (i == 0 and tracked.* == r.end)))
        {
            result[i] = .{ .start = start + 1, .end = start + 1 };
            if (i == 0) next_tracked = null;
            special = true;
            continue;
        }
        const selected = r.start != r.end;
        const surround = close != 0 and opts.surround and selected;
        const pair_insert = close != 0 and opts.close and !selected and
            (r.start == old.len or std.mem.indexOfScalar(u8, " \t\n)]},;:", old[r.start]) != null);
        const src = if (surround) try std.mem.concat(arena, u8, &.{ typed, old[r.start..r.end], pair[1..] }) else if (pair_insert) &pair else typed;
        const end = start + if (pair_insert) @as(usize, 1) else src.len;
        result[i] = if (surround) (if (cur.anchor <= cur.caret)
            .{ .start = start + 1, .end = end - 1 }
        else
            .{ .start = end - 1, .end = start + 1 }) else .{ .start = end, .end = end };
        edits[n] = .{ .range = r, .text = src };
        n += 1;
        removed += r.end - r.start;
        added += src.len;
        if (i == 0) {
            next_tracked = if (pair_insert) end else if (tracked.*) |at|
                (if (cursors.len == 1 and r.end <= at) at - (r.end - r.start) + src.len else null)
            else
                null;
        }
        special = special or surround or pair_insert or tracked.* != null;
    }
    if (!special) return false;
    if (n != 0) try value.replaceEach(edits[0..n], saved[0..indexes.len]);
    for (cursors.slice(), result[0..indexes.len]) |*cur, r| cur.* = .{
        .anchor = grapheme.ceil(value.text(), r.start),
        .caret = grapheme.ceil(value.text(), r.end),
    };
    tracked.* = next_tracked;
    cursors.coalesce();
    return true;
}

pub fn pairAt(text: []const u8, at: usize) bool {
    if (at == 0 or at >= text.len) return false;
    return switch (text[at - 1]) {
        '(' => text[at] == ')',
        '[' => text[at] == ']',
        '{' => text[at] == '}',
        else => false,
    };
}
