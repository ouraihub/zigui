//! Caret motion and word boundaries for text fields.
const std = @import("std");
const Context = @import("../frame/context.zig").Context;
const input = @import("../core/input.zig");
const editor = @import("../text/edit_buffer.zig");
const visual = @import("view/visual.zig");
const grapheme = @import("../text/grapheme.zig");
const Cursor = @import("cursors.zig").Cursor;

pub const Geometry = struct {
    metrics: visual.Metrics,
    width: f32,
    multiline: bool,
    wrap: bool,
    revision: *u64,
    lines: *?visual.Lines,
    folds: *const @import("view/folds.zig").Folds,

    pub fn map(g: Geometry, c: *Context, value: *const editor.EditBuffer) visual.Lines {
        if (g.lines.* == null or g.revision.* != value.revision) {
            g.lines.* = visual.Lines.init(c, g.metrics, value.text(), g.multiline, g.wrap, g.width);
            g.revision.* = value.revision;
        }
        return g.folds.project(c, g.lines.*.?);
    }
};

pub fn move(cur: *Cursor, event: input.KeyEvent, text: []const u8, c: *Context, value: *const editor.EditBuffer, geometry: Geometry) void {
    const mods = event.mods;
    const key = event.key;
    if (key != .up and key != .down) cur.preferred_x = null;
    switch (key) {
        .left, .right => {
            const range = cur.range();
            const left = key == .left;
            const dest = if (!mods.shift and range.start != range.end)
                (if (left) range.start else range.end)
            else if (mods.ctrl)
                word(text, cur.caret, left, geometry.multiline)
            else
                step(text, cur.caret, left, geometry.multiline);
            cur.move(dest, mods.shift);
        },
        .home, .end => {
            const home = key == .home;
            const map = geometry.map(c, value);
            const row = map.index(cur.caret, cur.upstream);
            const line = map.range(row);
            const dest = if (home) (if (mods.ctrl) 0 else line.start) else (if (mods.ctrl) text.len else line.end);
            cur.move(dest, mods.shift);
            cur.upstream = !home and !mods.ctrl and row + 1 < map.rows.len and dest == map.rows[row + 1].start;
        },
        .up, .down => {
            const map = geometry.map(c, value);
            const row = map.index(cur.caret, cur.upstream);
            const line = map.range(row);
            const x = cur.preferred_x orelse geometry.metrics.width(text[line.start..std.math.clamp(cur.caret, line.start, line.end)], false);
            cur.preferred_x = x;
            if (key == .up and row == 0 or key == .down and row + 1 == map.rows.len) return;
            const caret = map.hit(geometry.metrics, if (key == .up) row - 1 else row + 1, x, false);
            cur.move(caret.at, mods.shift);
            cur.upstream = caret.upstream;
        },
        else => unreachable,
    }
}

const WordClass = enum { whitespace, word, punctuation, non_ascii };

fn class(ch: u8) WordClass {
    if (std.ascii.isWhitespace(ch)) return .whitespace;
    if (std.ascii.isAlphanumeric(ch) or ch == '_') return .word;
    return if (ch < 0x80) .punctuation else .non_ascii;
}

pub fn step(text: []const u8, at: usize, left: bool, clusters: bool) usize {
    if (clusters) return if (left) grapheme.prev(text, at) else grapheme.next(text, at);
    return if (left) visual.prev(text, at) else visual.next(text, at);
}

pub fn word(text: []const u8, caret: usize, left: bool, clusters: bool) usize {
    var i = caret;
    if (left) {
        while (i > 0 and class(text[step(text, i, true, clusters)]) == .whitespace) i = step(text, i, true, clusters);
        if (i == 0) return 0;
        i = step(text, i, true, clusters);
        const kind = class(text[i]);
        if (kind != .non_ascii) while (i > 0 and class(text[step(text, i, true, clusters)]) == kind) {
            i = step(text, i, true, clusters);
        };
    } else if (i < text.len) {
        const kind = class(text[i]);
        if (kind != .whitespace) i = step(text, i, false, clusters);
        if (kind != .non_ascii) while (i < text.len and class(text[i]) == kind) {
            i = step(text, i, false, clusters);
        };
        while (i < text.len and class(text[i]) == .whitespace) i = step(text, i, false, clusters);
    }
    return i;
}
