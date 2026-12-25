//! Shared clipboard handling for keyboard and pointer editing.
const std = @import("std");
const Context = @import("../frame/context.zig").Context;
const editor = @import("../text/edit_buffer.zig");
const indentation = @import("edits/indent.zig");
const Cursors = @import("cursors.zig").Cursors;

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

pub fn normalize(c: *Context, text: []const u8, multi: bool) error{OutOfMemory}![]const u8 {
    if (std.mem.indexOfAny(u8, text, if (multi) "\r" else "\r\n") == null) return text;
    const out = try c.alloc().alloc(u8, text.len);
    var len: usize = 0;
    for (text, 0..) |ch, i| {
        if (ch == '\r' and i + 1 < text.len and text[i + 1] == '\n') continue;
        out[len] = if (ch == '\r' or ch == '\n') (if (multi) '\n' else ' ') else ch;
        len += 1;
    }
    return out[0..len];
}

pub fn replaceSelections(value: *editor.EditBuffer, cursors: *Cursors, text: []const u8, multi: bool) editor.Error!void {
    var ranges: [editor.max_cursors]editor.Range = undefined;
    for (cursors.slice(), 0..) |cur, i| ranges[i] = cur.range();
    try cursors.replace(value, ranges[0..cursors.len], text, multi);
}

pub fn paste(
    c: *Context,
    value: *editor.EditBuffer,
    cursors: *Cursors,
    indent: ?indentation.Indent,
    multiline: bool,
) editor.Error!void {
    const clip = c.clipboard orelse return;
    const raw = clip.read(c.alloc()) orelse return;
    const src = try normalize(c, raw, multiline);
    if (src.len == 0) return;
    if (indent) |prefs| {
        try indentation.apply(c.alloc(), value, cursors, prefs, .{ .paste = src });
    } else try replaceSelections(value, cursors, src, multiline);
}

pub fn applyAccessible(
    c: *Context,
    id: @import("../core/types.zig").Id,
    value: *editor.EditBuffer,
    cursors: *Cursors,
    multiline: bool,
) ?editor.Error!void {
    const request = c.accessible_edit orelse return null;
    if (request.id != id) return null;
    c.accessible_edit = null;
    const before = value.revision;
    const result: editor.Error!void = if (normalize(c, request.text, multiline)) |src|
        cursors.replace(value, &.{.{ .start = 0, .end = value.text().len }}, src, multiline)
    else |err|
        err;
    request.result = result;
    if (before != value.revision) c.changed = true;
    return result;
}
