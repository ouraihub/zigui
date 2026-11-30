//! Shared clipboard handling for keyboard and pointer editing.
const std = @import("std");
const Context = @import("context.zig").Context;
const editor = @import("edit_buffer.zig");
const Cursors = @import("editor_cursors.zig").Cursors;

pub fn copy(c: *Context, cursors: *Cursors, text: []const u8) editor.Error!bool {
    const clip = c.clipboard orelse return false;
    var selections: [editor.max_cursors]editor.Range = undefined;
    var n: usize = 0;
    for (cursors.slice()) |cur| {
        const r = cur.range();
        if (r.start == r.end) continue;
        selections[n] = r;
        n += 1;
    }
    if (n == 0) return false;
    std.mem.sortUnstable(editor.Range, selections[0..n], {}, struct {
        fn less(_: void, a: editor.Range, b: editor.Range) bool {
            return a.start < b.start;
        }
    }.less);
    var pieces: [editor.max_cursors][]const u8 = undefined;
    for (selections[0..n], pieces[0..n]) |r, *piece| piece.* = text[r.start..r.end];
    return clip.write(if (n == 1) pieces[0] else try std.mem.join(c.alloc(), "\n", pieces[0..n]));
}
