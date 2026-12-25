//! Plans mirrored identifier edits against the current committed text.
const std = @import("std");
const editor = @import("../../text/edit_buffer.zig");
const Cursors = @import("../cursors.zig").Cursors;
const grapheme = @import("../../text/grapheme.zig");
const Range = editor.Range;

pub const State = struct {
    value: ?*const editor.EditBuffer = null,
    revision: u64 = 0,
    ranges: [editor.max_cursors]Range = undefined,
    len: usize = 0,
    primary: usize = 0,

    pub fn retain(s: *State, value: *const editor.EditBuffer, cursors: *Cursors) void {
        if (s.len != 0 and (s.value != value or s.revision != value.revision or cursors.len != 1 or
            !contains(s.ranges[s.primary], cursors.primary().range()))) s.len = 0;
    }
};

/// Returns false when the edit is not eligible for mirroring. A batch failure
/// propagates without changing either the text or the primary cursor.
pub fn replace(s: *State, value: *editor.EditBuffer, cursors: *Cursors, fresh: []const Range, edit: Range, src: []const u8, clusters: bool) editor.Error!bool {
    s.retain(value, cursors);
    const links = if (fresh.len != 0) fresh else s.ranges[0..s.len];
    if (cursors.len != 1 or links.len < 2 or links.len > editor.max_cursors or edit.start > edit.end or
        (edit.start == edit.end and src.len == 0) or !wordBytes(src)) return false;

    var storage: [editor.max_cursors]Range = undefined;
    const ordered = storage[0..links.len];
    @memcpy(ordered, links);
    if (fresh.len != 0) std.mem.sortUnstable(Range, ordered, {}, struct {
        fn less(_: void, a: Range, b: Range) bool {
            return a.start < b.start;
        }
    }.less);

    const text = value.text();
    var word: []const u8 = "";
    var previous_end: usize = 0;
    var primary: ?usize = null;
    for (ordered, 0..) |r, i| {
        if (r.start < previous_end or r.start > r.end or r.end > text.len or
            (r.start == r.end and (fresh.len != 0 or (i != 0 and r.start == previous_end)))) return false;
        const bytes = text[r.start..r.end];
        if (i == 0) {
            if (!wordBytes(bytes)) return false;
            word = bytes;
        } else if (!std.mem.eql(u8, word, bytes)) return false;
        if (grapheme.floor(text, r.start) != r.start or grapheme.floor(text, r.end) != r.end) return false;
        previous_end = r.end;
        if (contains(r, edit)) {
            if (primary != null) return false;
            primary = i;
        }
    }

    const i = primary orelse return false;
    if (fresh.len == 0 and i != s.primary) return false;
    const start = edit.start - ordered[i].start;
    const end = edit.end - ordered[i].start;
    const removed = end - start;
    const len = word.len - removed;
    for (ordered) |*r| {
        const base = r.start;
        r.* = .{ .start = base + start, .end = base + end };
    }
    const cur = cursors.primary().*;
    try value.replaceMany(ordered, src, &.{.{ .start = cur.anchor, .end = cur.caret }});
    const at = edit.start - i * removed + (i + 1) * src.len;
    cursors.reset(if (clusters) grapheme.ceil(value.text(), at) else at);
    s.len = ordered.len;
    s.value = value;
    s.revision = value.revision;
    s.primary = i;
    // Each earlier occurrence contributes the same byte delta to later positions.
    for (ordered, 0..) |r, j| {
        const rebased = r.start - start - j * removed + j * src.len;
        s.ranges[j] = .{ .start = rebased, .end = rebased + len + src.len };
    }
    s.retain(value, cursors);
    return true;
}

fn contains(outer: Range, inner: Range) bool {
    return outer.start <= inner.start and inner.end <= outer.end;
}

fn wordBytes(bytes: []const u8) bool {
    for (bytes) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '_') return false;
    return true;
}
