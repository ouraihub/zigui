//! Pointer selection and delayed in-buffer movement as one undoable edit.
const Context = @import("context.zig").Context;
const editor = @import("edit_buffer.zig");
const Cursors = @import("editor_cursors.zig").Cursors;
const Caret = @import("text_field_visual.zig").Caret;
const Rect = @import("types.zig").Rect;

pub const Drag = union(enum) {
    none,
    selecting,
    pending: struct { at: usize, since: u64 },
    moving,

    pub fn update(self: *Drag, c: *Context, value: *editor.EditBuffer, cursors: *Cursors, caret: Caret, delay: ?u32, multi: bool, rect: Rect) editor.Error!void {
        const input = &c.input;
        if (input.pressed) {
            if (multi) {
                self.* = .none;
                cursors.toggle(caret);
                return;
            }
            const range = cursors.primary().range();
            if (delay != null and cursors.len == 1 and input.pointer_mods == (@import("input.zig").Mods{}) and range.start <= caret.at and caret.at < range.end) {
                self.* = .{ .pending = .{ .at = caret.at, .since = c.time_ms } };
            } else {
                cursors.reset(caret.at);
                self.* = .selecting;
            }
        }
        if (self.* == .pending) {
            const pending = self.pending;
            if (delay != null and c.time_ms -| pending.since >= delay.? and (!input.released or caret.at != pending.at)) {
                self.* = .moving;
            } else if (caret.at != pending.at or input.released) {
                cursors.reset(pending.at);
                self.* = .selecting;
            }
        }
        if (self.* == .selecting) {
            const cursor = cursors.primary();
            cursor.move(caret.at, !input.pressed);
            cursor.upstream = caret.upstream;
            cursor.preferred_x = null;
        }
        if (input.released) {
            const drop = self.* == .moving and delay != null and rect.contains(input.pointer);
            self.* = .none;
            if (drop) try move(c, value, cursors, caret.at);
        }
    }
};

fn move(c: *Context, value: *editor.EditBuffer, cursors: *Cursors, at: usize) editor.Error!void {
    const cursor = cursors.primary();
    const range = cursor.range();
    if (range.start == range.end or (at >= range.start and at <= range.end)) return;
    const text = try c.alloc().dupe(u8, value.text()[range.start..range.end]);
    const insert: editor.Replacement = .{ .range = .{ .start = at, .end = at }, .text = text };
    const erase: editor.Replacement = .{ .range = range, .text = "" };
    const first = at < range.start;
    const start = if (first) at else at - text.len;
    try value.replaceEach(if (first) &.{ insert, erase } else &.{ erase, insert }, &.{.{ .start = cursor.anchor, .end = cursor.caret }});
    cursors.reset(@import("editor_grapheme.zig").floor(value.text(), start));
    cursors.primary().move(@import("editor_grapheme.zig").ceil(value.text(), start + text.len), true);
}

test "selection drop moves Unicode text without exceeding the existing byte limit and undoes atomically" {
    const t = @import("std").testing;
    var tester = try @import("tester.zig").Tester.init(t.allocator, .{});
    defer tester.deinit();
    var value = editor.EditBuffer.init(t.allocator);
    defer value.deinit();
    value.max_bytes = 7;
    try value.setText("a😀bc");
    var cursors: Cursors = .{};
    cursors.reset(5);
    cursors.primary().move(1, true);
    try move(&tester.ctx, &value, &cursors, 7);
    try t.expectEqualStrings("abc😀", value.text());
    try t.expectEqual(editor.Range{ .start = 3, .end = 7 }, cursors.primary().range());
    try t.expectEqual(editor.Range{ .start = 5, .end = 1 }, (try value.undo()).?);
    try t.expectEqualStrings("a😀bc", value.text());
}
