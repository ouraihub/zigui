//! Indentation edits for code fields: Tab and Shift+Tab, Enter carry-over, and paste.
const std = @import("std");
const editor = @import("../../text/edit_buffer.zig");
const Cursors = @import("../cursors.zig").Cursors;
const grapheme = @import("../../text/grapheme.zig");
const Allocator = std.mem.Allocator;

pub const AutoIndent = enum { syntax_aware, preserve_indent, none };

pub const Indent = struct {
    tab_size: u8 = 4,
    hard_tabs: bool = false,
    auto_indent: AutoIndent = .syntax_aware,
    on_paste: bool = true,
    /// Language-provided line comment marker, including any conventional trailing space.
    line_comment_prefix: ?[]const u8 = null,

    /// One indentation unit; the buffer must hold `tab_size` bytes.
    pub fn unit(self: Indent, buf: []u8) []const u8 {
        if (self.hard_tabs) return "\t";
        const n = @min(buf.len, @max(1, self.tab_size));
        @memset(buf[0..n], ' ');
        return buf[0..n];
    }
};

pub fn lineStart(text: []const u8, at: usize) usize {
    return if (std.mem.lastIndexOfScalar(u8, text[0..at], '\n')) |i| i + 1 else 0;
}

/// Leading spaces and tabs of the line containing `at`.
pub fn leading(text: []const u8, at: usize) []const u8 {
    const start = lineStart(text, at);
    var end = start;
    while (end < text.len and (text[end] == ' ' or text[end] == '\t')) end += 1;
    return text[start..end];
}

/// Display columns of an indentation run.
pub fn columns(run: []const u8, tab_size: u8) usize {
    var col: usize = 0;
    const size = @max(1, tab_size);
    for (run) |ch| {
        if (ch == '\t') col = (col / size + 1) * size else if (ch & 0xc0 != 0x80) {
            col += 1;
        }
    }
    return col;
}

/// Text inserted for Enter at `at`: a newline plus carried indentation and, when the
/// caret is in a line comment, its language-provided prefix.
pub fn newline(arena: Allocator, text: []const u8, at: usize, opts: Indent) Allocator.Error![]const u8 {
    const start = lineStart(text, at);
    const run = leading(text, at);
    const keep = if (opts.auto_indent == .none) "" else run[0..@min(run.len, at - start)];
    var extra: []const u8 = "";
    var buf: [255]u8 = undefined;
    if (opts.auto_indent == .syntax_aware) {
        var i = at;
        // ponytail: bracket heuristic until languages supply indentation queries.
        while (i > start and (text[i - 1] == ' ' or text[i - 1] == '\t')) i -= 1;
        if (i > start and std.mem.indexOfScalar(u8, "{[(", text[i - 1]) != null) extra = opts.unit(&buf);
    }
    var comment: []const u8 = "";
    if (opts.line_comment_prefix) |prefix| {
        const content = text[start..at];
        const trimmed = std.mem.trimStart(u8, content, " \t");
        const token = std.mem.trimEnd(u8, prefix, " \t");
        if (std.mem.startsWith(u8, trimmed, token)) {
            comment = prefix;
            extra = "";
        }
    }
    return std.mem.concat(arena, u8, &.{ "\n", keep, extra, comment });
}

/// Re-indents pasted lines after the first so they keep their shape relative to the caret.
pub fn paste(arena: Allocator, text: []const u8, at: usize, src: []const u8, opts: Indent) Allocator.Error![]const u8 {
    if (!opts.on_paste or std.mem.indexOfScalar(u8, src, '\n') == null) return src;
    const target = leading(text, at);
    var common: ?usize = null;
    var lines = std.mem.splitScalar(u8, src, '\n');
    _ = lines.next();
    while (lines.next()) |line| {
        if (std.mem.trim(u8, line, " \t").len == 0) continue;
        var n: usize = 0;
        while (n < line.len and (line[n] == ' ' or line[n] == '\t')) n += 1;
        common = @min(common orelse n, n);
    }
    const strip = common orelse return src;
    var out: std.ArrayList(u8) = .empty;
    lines = std.mem.splitScalar(u8, src, '\n');
    try out.appendSlice(arena, lines.next().?);
    while (lines.next()) |line| {
        try out.append(arena, '\n');
        if (std.mem.trim(u8, line, " \t").len == 0) continue;
        try out.appendSlice(arena, target);
        try out.appendSlice(arena, line[@min(strip, line.len)..]);
    }
    return out.items;
}

pub const Action = union(enum) { enter, tab, outdent, paste: []const u8 };

pub fn apply(arena: Allocator, value: *editor.EditBuffer, cursors: *Cursors, opts: Indent, action: Action) editor.Error!void {
    const text = value.text();
    var saved: [editor.max_cursors]editor.Range = undefined;
    var sorted: [editor.max_cursors]editor.Range = undefined;
    const n = cursors.len;
    var shift_lines = action == .outdent;
    for (cursors.slice(), 0..) |cur, i| {
        saved[i] = .{ .start = cur.anchor, .end = cur.caret };
        sorted[i] = cur.range();
        if (action == .tab and sorted[i].start != sorted[i].end) shift_lines = true;
    }
    const ranges = sorted[0..n];
    std.mem.sortUnstable(editor.Range, ranges, {}, struct {
        fn less(_: void, l: editor.Range, r: editor.Range) bool {
            return l.start < r.start;
        }
    }.less);
    var spaces: [255]u8 = undefined;
    const unit = opts.unit(&spaces);
    var local: [editor.max_cursors]editor.Replacement = undefined;
    const edits = if (shift_lines) try lineEdits(arena, text, ranges, unit, opts.tab_size, action == .outdent) else blk: {
        for (ranges, local[0..n]) |r, *edit| {
            const src = switch (action) {
                .enter => try newline(arena, text, r.start, opts),
                .tab => if (opts.hard_tabs) unit else unit[0 .. unit.len - columns(text[lineStart(text, r.start)..r.start], opts.tab_size) % unit.len],
                .paste => |src| try paste(arena, text, r.start, src, opts),
                .outdent => unreachable,
            };
            edit.* = .{ .range = r, .text = src };
        }
        break :blk local[0..n];
    };
    if (edits.len == 0) return;
    try value.replaceEach(edits, saved[0..n]);
    for (cursors.slice()) |*cur| {
        const r = cur.range();
        const anchor = if (shift_lines) position(edits, cur.anchor, false) else position(edits, r.start, true);
        const caret = if (shift_lines) position(edits, cur.caret, false) else anchor;
        cur.* = .{ .anchor = grapheme.ceil(value.text(), anchor), .caret = grapheme.ceil(value.text(), caret) };
    }
    cursors.coalesce();
}

fn lineEdits(arena: Allocator, text: []const u8, ranges: []const editor.Range, unit: []const u8, tab_size: u8, outdent: bool) Allocator.Error![]const editor.Replacement {
    var edits: std.ArrayList(editor.Replacement) = .empty;
    var next: usize = 0;
    for (ranges) |r| {
        var start = @max(next, lineStart(text, r.start));
        const last = if (r.start == r.end) r.end else r.end - 1;
        while (start <= last) {
            const end = std.mem.indexOfScalarPos(u8, text, start, '\n') orelse text.len;
            if (outdent) {
                var cut = start;
                while (cut < end and cut - start < @max(1, tab_size) and text[cut] == ' ') cut += 1;
                if (cut < end and cut - start < @max(1, tab_size) and text[cut] == '\t') cut += 1;
                if (start != cut) try edits.append(arena, .{ .range = .{ .start = start, .end = cut }, .text = "" });
            } else try edits.append(arena, .{ .range = .{ .start = start, .end = start }, .text = unit });
            next = end + 1;
            start = next;
        }
    }
    return edits.items;
}

fn position(edits: []const editor.Replacement, at: usize, collapse: bool) usize {
    var removed: usize = 0;
    var added: usize = 0;
    for (edits) |edit| {
        const r = edit.range;
        if (at < r.start) break;
        if (collapse and at == r.start) return r.start - removed + added + edit.text.len;
        if (!collapse and at <= r.end) return r.start - removed + added + if (r.start == r.end) edit.text.len else 0;
        removed += r.end - r.start;
        added += edit.text.len;
    }
    return at - removed + added;
}

test "enter carries indentation and opens a block after a bracket" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = "    if (x) {";
    try t.expectEqualStrings("\n        ", try newline(a, src, src.len, .{}));
    try t.expectEqualStrings("\n    ", try newline(a, src, src.len, .{ .auto_indent = .preserve_indent }));
    try t.expectEqualStrings("\n", try newline(a, src, src.len, .{ .auto_indent = .none }));
    try t.expectEqualStrings("\n\t\t", try newline(a, "\tfoo(", 5, .{ .hard_tabs = true }));
}

test "tab shifts every selected line and paste keeps relative indentation" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var value = editor.EditBuffer.init(t.allocator);
    defer value.deinit();
    try value.setText("a\n  b\nc");
    var cursors: Cursors = .{};
    cursors.reset(0);
    cursors.primary().move(5, true);
    try apply(a, &value, &cursors, .{ .tab_size = 2 }, .tab);
    try t.expectEqualStrings("  a\n    b\nc", value.text());
    try apply(a, &value, &cursors, .{ .tab_size = 2 }, .outdent);
    try t.expectEqualStrings("a\n  b\nc", value.text());
    try t.expectEqualStrings("x\n    y\n      z", try paste(a, "    ", 4, "x\n  y\n    z", .{}));
    try t.expectEqualStrings("x\n  y", try paste(a, "    ", 4, "x\n  y", .{ .on_paste = false }));
    try value.setText("  a{\nb");
    cursors.reset(4);
    cursors.toggle(.{ .at = 6 });
    try apply(a, &value, &cursors, .{ .tab_size = 2 }, .enter);
    try t.expectEqualStrings("  a{\n    \nb\n", value.text());
    _ = try value.undoSelections();
    try t.expectEqualStrings("  a{\nb", value.text());
    try t.expectEqual(@as(usize, 8), columns("\t  \t", 4));
}
