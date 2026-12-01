//! Keyboard, clipboard, undo, and linked edits for a text field.
const std = @import("std");
const field = @import("text_field.zig");
const Context = @import("context.zig").Context;
const input = @import("input.zig");
const editor = @import("edit_buffer.zig");
const motion = @import("text_field_motion.zig");
const Geometry = motion.Geometry;
const grapheme = @import("editor_grapheme.zig");
const indentation = @import("text_field_indent.zig");
const pairs = @import("text_field_pairs.zig");
const clipboard = @import("text_field_clipboard.zig");
const replaceSelections = clipboard.replaceSelections;
const pasteClipboard = clipboard.paste;
const linked = @import("text_field_linked.zig");
const Options = field.Options;
const Response = field.Response;
const CompletionKey = field.CompletionKey;
const State = field.State;

/// Dispatches committed character input and editor shortcuts for the focused field.
pub fn edit(
    c: *Context,
    value: *editor.EditBuffer,
    s: *State,
    geometry: Geometry,
    opts: Options,
    appearance: Options.Appearance,
    reply: *Response,
    before: u64,
    link_enabled: bool,
) editor.Error!void {
    const multiline = geometry.multiline;
    const indent = if (multiline) opts.indent else null;
    const ime_commit = c.input.ime_commit != null;
    if (c.input.text().len > 0 and (!reply.composing or ime_commit)) {
        if (appearance.hide_mouse != .never and !c.input.pointer_down) c.pointer_hidden_owner = reply.id;
        const src = try clipboard.normalize(c, c.input.text(), multiline);
        if (src.len != 0) {
            const mirrored = link_enabled and try linked.replace(&s.linked_edit, value, &s.cursors, if (value.revision == before) opts.linked_ranges else &.{}, s.cursors.primary().range(), src, multiline);
            if (mirrored) s.paired_at = null;
            const paired = !mirrored and multiline and !ime_commit and src.len == 1 and
                (opts.auto_close_brackets or opts.auto_surround or opts.always_treat_brackets_as_autoclosed) and
                try pairs.typeByte(c.alloc(), value, &s.cursors, src, .{
                    .close = opts.auto_close_brackets,
                    .surround = opts.auto_surround,
                    .skip_existing = opts.always_treat_brackets_as_autoclosed,
                }, &s.paired_at);
            if (!mirrored and !paired) {
                try replaceSelections(value, &s.cursors, src, multiline);
                s.paired_at = null;
            }
        }
    }
    if (reply.composing) return;
    const password = opts.password;
    for (c.input.keys()) |event| {
        const mods = event.mods;
        if (mods.alt or mods.super) continue;
        if (c.completion_target == reply.id and (mods == (input.Mods{}) or
            (event.key == .enter and mods == (input.Mods{ .ctrl = true }))))
        {
            const key: ?CompletionKey = switch (event.key) {
                .up => .up,
                .down => .down,
                .tab, .enter => .accept,
                .escape => .dismiss,
                else => null,
            };
            if (key) |action| {
                reply.completion = action;
                continue;
            }
        }
        const text = value.text();
        const cursors = &s.cursors;
        var action = true;
        const revision = value.revision;
        defer s.linked_edit.retain(value, cursors);
        defer if (revision != value.revision) {
            s.paired_at = null;
        };
        switch (event.key) {
            .enter => {
                if (opts.report_navigation and mods != (input.Mods{})) continue;
                const submit = switch (opts.submit) {
                    .standard => mods.ctrl or !multiline,
                    .modifier_enter => (mods.ctrl and !mods.shift) or !multiline,
                    .enter => !mods.shift or !multiline,
                };
                if (submit) reply.submitted = true else if (indent) |prefs|
                    try indentation.apply(c.alloc(), value, cursors, prefs, .enter)
                else
                    try replaceSelections(value, cursors, "\n", multiline);
            },
            .tab => {
                if (mods.ctrl or c.tab_target != reply.id) continue;
                const prefs = indent orelse continue;
                try indentation.apply(c.alloc(), value, cursors, prefs, if (mods.shift) .outdent else .tab);
            },
            .left, .right, .home, .end, .up, .down => {
                if (!multiline and (event.key == .up or event.key == .down)) {
                    if (opts.report_navigation and mods == (input.Mods{})) reply.navigation = if (event.key == .up) .up else .down;
                    continue;
                }
                for (cursors.slice()) |*cur| motion.move(cur, event, text, c, value, geometry);
                cursors.coalesce();
            },
            .backspace, .delete => {
                var ranges: [editor.max_cursors]editor.Range = undefined;
                const left = event.key == .backspace;
                for (cursors.slice(), 0..) |cur, i| {
                    ranges[i] = cur.range();
                    if (ranges[i].start == ranges[i].end) {
                        const at = if (mods.ctrl) motion.word(text, cur.caret, left, multiline) else motion.step(text, cur.caret, left, multiline);
                        if (left) {
                            ranges[i].start = at;
                            if (!mods.ctrl and multiline and pairs.pairAt(text, cur.caret) and
                                (opts.always_treat_brackets_as_autoclosed or (i == 0 and s.paired_at == cur.caret))) ranges[i].end += 1;
                        } else ranges[i].end = at;
                    }
                }
                const mirrored = link_enabled and mods == (input.Mods{}) and try linked.replace(&s.linked_edit, value, cursors, if (revision == before) opts.linked_ranges else &.{}, ranges[0], "", multiline);
                if (!mirrored) try cursors.replace(value, ranges[0..cursors.len], "", multiline);
            },
            .a => {
                if (!mods.ctrl) continue;
                cursors.select(text, .all);
            },
            .c, .x => {
                if (!mods.ctrl or password) continue;
                if (try clipboard.copy(c, cursors, text) and event.key == .x)
                    try replaceSelections(value, cursors, "", multiline);
            },
            .v => {
                if (!mods.ctrl) continue;
                try pasteClipboard(c, value, cursors, indent, multiline);
            },
            .z => {
                if (!mods.ctrl or mods.shift) continue;
                if (try value.undoSelections()) |selections| {
                    cursors.restore(selections.slice(), appearance.multi_cursor_modifier != null);
                    if (multiline) for (cursors.slice()) |*cur| {
                        cur.anchor = grapheme.floor(value.text(), cur.anchor);
                        cur.caret = grapheme.floor(value.text(), cur.caret);
                    };
                    cursors.coalesce();
                }
            },
            .escape => {
                if (cursors.len == 1 or mods != (input.Mods{})) continue;
                cursors.len = 1;
            },
            else => action = false,
        }
        if (action and appearance.hide_mouse == .on_typing_and_action and !c.input.pointer_down) c.pointer_hidden_owner = reply.id;
    }
}
