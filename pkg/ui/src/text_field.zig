//! Retained selection and scrolling over a caller-owned UTF-8 value.
const std = @import("std");
const Context = @import("context.zig").Context;
const widgets = @import("widgets.zig");
const types = @import("types.zig");
const input = @import("input.zig");
const editor = @import("edit_buffer.zig");
const visual = @import("text_field_visual.zig");
const grapheme = @import("editor_grapheme.zig");
const Cursors = @import("editor_cursors.zig").Cursors;
const Cursor = @import("editor_cursors.zig").Cursor;

pub const Options = struct {
    pub const Appearance = @import("editor_appearance.zig").Appearance;
    pub const max_cursors = editor.max_cursors;

    /// Stable structural identity. Defaults to `label` for static fields.
    /// Keep this independent from translated text and the field value.
    key: ?[]const u8 = null,
    /// Visible lines; values above one enable newline insertion. Ignored for passwords.
    rows: u16 = 1,
    /// Grow from `rows` to this many visual lines. Enables multiline editing at one row.
    max_rows: ?u16 = null,
    /// Wrap visual lines to the actual field width; single-line and password fields ignore it.
    wrap: bool = false,
    submit: Submit = .standard,
    password: bool = false,
    /// Hint shown only when the committed and composing values are both empty.
    placeholder: ?[]const u8 = null,
    /// Use the parent surface and omit the resting outline; focus remains visible.
    inset: bool = false,
    background: ?types.Color = null,
    /// Uniform inner padding; null uses the theme gap.
    padding: ?f32 = null,
    /// Report unmodified vertical arrows in a single-line field, e.g. for a picker.
    report_navigation: bool = false,
    /// Keep the value visible while a pending host operation prevents editing.
    read_only: bool = false,
    font_size: ?f32 = null,
    mono: bool = false,
    font: ?@import("text.zig").Font = null,
    font_weight: ?@import("text.zig").Weight = null,
    /// Row height as a multiple of font size. Null uses natural font metrics.
    line_height: ?f32 = null,
    appearance: Appearance = .{},
};

/// Enter policy for multiline fields. Shift+Enter always inserts a line break.
pub const Submit = enum { standard, enter, modifier_enter };

pub const CompletionKey = enum { up, down, accept, dismiss };

pub const Response = struct {
    id: types.Id = 0,
    /// Current committed byte offsets, only exposed for a focused, editable non-password field.
    /// Primary and secondary selections, in cursor order; frame lifetime.
    selections: []const editor.Range = &.{},
    selection: ?editor.Range = null,
    /// Completion gets its keys before the editor or window handles them.
    completion: ?CompletionKey = null,
    composing: bool = false,
    revision: u64 = 0,
    changed: bool = false,
    submitted: bool = false,
    navigation: ?enum { up, down } = null,
    failure: ?editor.Error = null,
};

const State = struct {
    cursors: Cursors = .{},
    revision: ?u64 = null,
    multiline: bool = false,
    scroll: types.Point = .{},
    drag: bool = false,
    preedit_signature: ?u64 = null,
    motion: visual.Motion = .{},
};

/// Builds an editable field. `label` is its accessible name, not its identity or value.
/// `opts.key` must remain stable while the field's logical identity remains the same.
/// One field owns editing of `value` while focused; use `setText` for host updates.
/// Default: Enter submits a single line; Ctrl+Enter submits either mode.
/// Never use a secret for `label`. Passwords neither publish values nor copy/cut.
pub fn textField(c: *Context, label: []const u8, value: *editor.EditBuffer, opts: Options) Response {
    const rows = if (opts.password) 1 else @max(1, opts.rows);
    const multiline = !opts.password and (rows > 1 or opts.max_rows != null);
    const wrap = multiline and opts.wrap;
    const m = c.theme.controls;
    const appearance: Options.Appearance = if (multiline and !opts.read_only) opts.appearance else .{};
    const multi = appearance.multi_cursor_modifier != null;
    const metrics: visual.Metrics = .{ .text = c.text, .style = c.theme.textStyle(.{
        .size = opts.font_size,
        .mono = opts.mono,
        .font = opts.font,
        .weight = opts.font_weight,
    }), .line_height = opts.line_height, .clusters = multiline };
    const pad = opts.padding orelse m.gap;
    const line_height = metrics.lineHeight();
    c.key(opts.key orelse label);
    const field = widgets.div(c).wFull().p(pad).clip().rounded(c.theme.radius);
    if (!opts.inset) _ = field.bg(opts.background orelse c.theme.surface);
    defer field.end();
    const hit = field.interact(.{ .name = label, .cursor = if (opts.read_only) .arrow else .text, .focusable = !opts.read_only });
    const s = c.useState(State, hit.id);
    const before = value.revision;
    if (s.revision != before) {
        s.cursors.reset(value.text().len);
        s.drag = false;
    }
    if (multiline and !s.multiline) {
        const cur = s.cursors.primary();
        cur.anchor = grapheme.floor(value.text(), cur.anchor);
        cur.caret = grapheme.floor(value.text(), cur.caret);
    }
    s.multiline = multiline;
    const marked = if (opts.password) null else c.preedit(hit.id);
    const signature = if (marked != null and appearance.hide_mouse != .never) std.hash.Wyhash.hash(marked.?.caret, marked.?.text) else null;
    if (signature != null and signature != s.preedit_signature and !c.input.pointer_down) c.pointer_hidden_owner = hit.id;
    s.preedit_signature = signature;
    if (!hit.focused or !multi or marked != null or c.input.ime_commit != null) s.cursors.len = 1;
    const primary = s.cursors.primary();
    const previous = primary.*;
    var reply: Response = .{ .id = hit.id, .composing = marked != null or c.input.ime_commit != null };
    const rect = c.rectOf(hit.id) orelse types.Rect{ .w = c.size.w };
    const width = @max(0, rect.w - 2 * pad);
    const wrap_width = @max(0, width - m.stroke);
    if (wrap) c.node(field.index).built_width = rect.w;
    var lines: ?visual.Lines = null;
    var mapped_revision = before;
    if (c.accessible_edit) |request| {
        if (request.id == hit.id and !opts.password and !opts.read_only) {
            c.accessible_edit = null;
            const result: editor.Error!void = if (normalize(c, request.text, multiline)) |src|
                s.cursors.replace(value, &.{.{ .start = 0, .end = value.text().len }}, src, multiline)
            else |err|
                err;
            request.result = result;
            if (before != value.revision) c.changed = true;
            result catch |err| {
                reply.failure = err;
            };
        }
    }
    if (hit.focused and !opts.read_only) {
        if (marked == null and s.revision == before and
            c.input.ime_commit == null and
            (c.input.pressed or c.input.released or c.input.pointer_down) and
            (c.active == hit.id or c.released_active == hit.id))
        {
            const map = visual.Lines.init(c, metrics, value.text(), multiline, wrap, wrap_width);
            lines = map;
            const p = c.input.pointer;
            const y = @max(0, p.y - rect.y - pad + s.scroll.y);
            const row: usize = @intFromFloat(@min(@floor(y / line_height), @as(f32, @floatFromInt(map.rows.len - 1))));
            const caret = map.hit(metrics, row, p.x - rect.x - pad + s.scroll.x, opts.password);
            if (c.input.pressed) {
                s.drag = !addCursor(appearance.multi_cursor_modifier, c.input.pointer_mods);
                if (s.drag) s.cursors.reset(caret.at) else s.cursors.toggle(caret);
            }
            if (s.drag) {
                primary.move(caret.at, !c.input.pressed);
                primary.upstream = caret.upstream;
                primary.preferred_x = null;
            }
            if (c.input.released) s.drag = false;
        }
        edit(c, value, s, .{ .metrics = metrics, .width = wrap_width, .multiline = multiline, .wrap = wrap, .revision = &mapped_revision, .lines = &lines }, opts, appearance, &reply) catch |err| {
            reply.failure = err;
        };
    }
    s.revision = value.revision;
    reply.changed = before != value.revision;
    reply.revision = value.revision;
    if (hit.focused and !opts.read_only and !opts.password) {
        reply.selection = .{ .start = primary.anchor, .end = primary.caret };
        const selections = c.alloc().alloc(editor.Range, s.cursors.len) catch @import("context.zig").oom();
        for (selections, s.cursors.slice()) |*r, cur| r.* = .{ .start = cur.anchor, .end = cur.caret };
        reply.selections = selections;
    }
    if (hit.focused or !opts.inset) {
        _ = field.border(if (hit.focused) c.theme.focus else c.theme.border, m.stroke);
    }
    c.node(field.index).semantic = .{ .textbox = .{
        .value = if (opts.password) null else copyValue(c, value.text()),
        .multiline = multiline,
        .read_only = opts.read_only,
    } };
    const display = visual.display(c, .{
        .value = value.text(),
        .caret = primary.visualCaret(),
        .selection = primary.range(),
        .preedit = if (c.input.ime_commit == null) marked else null,
        .password = opts.password,
        .multiline = multiline,
    });
    const map: visual.Lines = if (!opts.password and marked == null and multiline and mapped_revision == value.revision and lines != null)
        .{ .text = display.text, .rows = lines.?.rows }
    else
        visual.Lines.init(c, metrics, display.text, multiline, wrap, wrap_width);
    const visible = if (opts.max_rows != null and !opts.password)
        std.math.clamp(map.rows.len, rows, @max(rows, opts.max_rows.?))
    else
        rows;
    const height = line_height * @as(f32, @floatFromInt(visible));
    _ = field.h(height + 2 * pad);
    if (value.text().len == 0 and marked == null) if (opts.placeholder) |hint| {
        const overlay = widgets.div(c).absolute(0, 0).w(width).h(height);
        defer overlay.end();
        widgets.text(c, hint, .{
            .size = metrics.style.size,
            .weight = metrics.style.weight,
            .mono = metrics.style.mono,
            .font = metrics.style.font,
            .color = c.theme.muted,
            .truncate = true,
        });
    };
    const secondary = c.alloc().alloc(visual.Secondary, s.cursors.len - 1) catch @import("context.zig").oom();
    for (secondary, s.cursors.slice()[1..]) |*item, cur| item.* = .{ .caret = cur.visualCaret(), .selection = cur.range() };
    const layout = visual.draw(c, metrics, map, display, .{
        .focused = hit.focused and !opts.read_only,
        .viewport = .{ .w = width, .h = height },
        .appearance = appearance,
        .background = if (opts.inset) opts.background orelse c.theme.background else opts.background orelse c.theme.surface,
        .secondary = secondary,
        .motion = &s.motion,
        .reset_blink = !std.meta.eql(previous, primary.*) or reply.changed or c.input.pressed or reply.composing or c.input.text().len != 0,
    }, &s.scroll);
    if (c.pointer_hidden_owner == hit.id and (appearance.hide_mouse == .never or !hit.focused)) c.pointer_hidden_owner = 0;
    // Password fields take committed Unicode only and never render raw preedit.
    if (hit.focused and !opts.password and !opts.read_only) c.reportCaret(field.index, .{
        .x = pad + layout.x,
        .y = pad + layout.y,
        .w = m.stroke,
        .h = metrics.lineHeight(),
    });
    return reply;
}

/// Applies one undoable completion edit to this build's focused field. The insertion
/// must not alias `value`; offsets refer to the current committed UTF-8 bytes.
pub fn replaceCompletion(c: *Context, field: Response, value: *editor.EditBuffer, range: editor.Range, text: []const u8) editor.Error!void {
    if (field.selection == null or field.composing or c.focus != field.id) return error.InvalidRange;
    const s = c.state.get(State, field.id) orelse return error.InvalidRange;
    if (field.revision != value.revision or s.revision != value.revision) return error.InvalidRange;
    const str = value.text();
    if (s.multiline and (range.start > range.end or range.end > str.len or
        grapheme.floor(str, range.start) != range.start or grapheme.floor(str, range.end) != range.end)) return error.InvalidRange;
    try s.cursors.replace(value, &.{range}, text, s.multiline);
    s.revision = value.revision;
    c.changed = true;
}

const Geometry = struct {
    metrics: visual.Metrics,
    width: f32,
    multiline: bool,
    wrap: bool,
    revision: *u64,
    lines: *?visual.Lines,

    fn map(g: Geometry, c: *Context, value: *const editor.EditBuffer) visual.Lines {
        if (g.lines.* == null or g.revision.* != value.revision) {
            g.lines.* = visual.Lines.init(c, g.metrics, value.text(), g.multiline, g.wrap, g.width);
            g.revision.* = value.revision;
        }
        return g.lines.*.?;
    }
};

fn addCursor(modifier: ?Options.Appearance.MultiCursor, mods: input.Mods) bool {
    return switch (modifier orelse return false) {
        .alt => mods == (input.Mods{ .alt = true }),
        .ctrl_or_cmd => if (@import("builtin").os.tag == .macos) mods == (input.Mods{ .super = true }) else mods == (input.Mods{ .ctrl = true }),
    };
}

fn edit(
    c: *Context,
    value: *editor.EditBuffer,
    s: *State,
    geometry: Geometry,
    opts: Options,
    appearance: Options.Appearance,
    reply: *Response,
) editor.Error!void {
    const multiline = geometry.multiline;
    const ime_commit = c.input.ime_commit != null;
    if (c.input.text().len > 0 and (!reply.composing or ime_commit)) {
        if (appearance.hide_mouse != .never and !c.input.pointer_down) c.pointer_hidden_owner = reply.id;
        try insert(c, value, s, c.input.text(), multiline);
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
        switch (event.key) {
            .enter => {
                if (opts.report_navigation and mods != (input.Mods{})) continue;
                const submit = switch (opts.submit) {
                    .standard => mods.ctrl or !multiline,
                    .modifier_enter => (mods.ctrl and !mods.shift) or !multiline,
                    .enter => !mods.shift or !multiline,
                };
                if (submit) reply.submitted = true else try replaceSelections(value, cursors, "\n", multiline);
            },
            .left, .right, .home, .end, .up, .down => {
                if (!multiline and (event.key == .up or event.key == .down)) {
                    if (opts.report_navigation and mods == (input.Mods{})) reply.navigation = if (event.key == .up) .up else .down;
                    continue;
                }
                for (cursors.slice()) |*cur| move(cur, event, text, c, value, geometry);
                cursors.coalesce();
            },
            .backspace, .delete => {
                var ranges: [editor.max_cursors]editor.Range = undefined;
                const left = event.key == .backspace;
                for (cursors.slice(), 0..) |cur, i| {
                    ranges[i] = cur.range();
                    if (ranges[i].start == ranges[i].end) {
                        const at = if (mods.ctrl) word(text, cur.caret, left, multiline) else step(text, cur.caret, left, multiline);
                        if (left) ranges[i].start = at else ranges[i].end = at;
                    }
                }
                try cursors.replace(value, ranges[0..cursors.len], "", multiline);
            },
            .a => {
                if (!mods.ctrl) continue;
                cursors.reset(0);
                cursors.primary().move(text.len, true);
            },
            .c, .x => {
                if (!mods.ctrl or password) continue;
                const clip = c.clipboard orelse continue;
                var selections: [editor.max_cursors]editor.Range = undefined;
                var n: usize = 0;
                for (cursors.slice()) |cur| {
                    const r = cur.range();
                    if (r.start != r.end) {
                        selections[n] = r;
                        n += 1;
                    }
                }
                if (n == 0) continue;
                std.mem.sortUnstable(editor.Range, selections[0..n], {}, struct {
                    fn lessThan(_: void, a: editor.Range, b: editor.Range) bool {
                        return a.start < b.start;
                    }
                }.lessThan);
                var pieces: [editor.max_cursors][]const u8 = undefined;
                for (selections[0..n], pieces[0..n]) |r, *piece| piece.* = text[r.start..r.end];
                const copied = if (n == 1) pieces[0] else try std.mem.join(c.alloc(), "\n", pieces[0..n]);
                if (clip.write(copied) and event.key == .x) try replaceSelections(value, cursors, "", multiline);
            },
            .v => {
                if (!mods.ctrl) continue;
                if (c.clipboard) |clip| if (clip.read(c.alloc())) |p| try insert(c, value, s, p, multiline);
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

fn move(cur: *Cursor, event: input.KeyEvent, text: []const u8, c: *Context, value: *const editor.EditBuffer, geometry: Geometry) void {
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
            const x = cur.preferred_x orelse geometry.metrics.width(text[line.start..@min(cur.caret, line.end)], false);
            cur.preferred_x = x;
            if (key == .up and row == 0 or key == .down and row + 1 == map.rows.len) return;
            const caret = map.hit(geometry.metrics, if (key == .up) row - 1 else row + 1, x, false);
            cur.move(caret.at, mods.shift);
            cur.upstream = caret.upstream;
        },
        else => unreachable,
    }
}

fn copyValue(c: *Context, value: []const u8) []const u8 {
    return c.alloc().dupe(u8, value) catch @import("context.zig").oom();
}

fn replaceSelections(value: *editor.EditBuffer, cursors: *Cursors, text: []const u8, multi: bool) editor.Error!void {
    var ranges: [editor.max_cursors]editor.Range = undefined;
    for (cursors.slice(), 0..) |cur, i| ranges[i] = cur.range();
    try cursors.replace(value, ranges[0..cursors.len], text, multi);
}

fn insert(
    c: *Context,
    value: *editor.EditBuffer,
    s: *State,
    text: []const u8,
    multi: bool,
) editor.Error!void {
    const src = try normalize(c, text, multi);
    if (src.len != 0) try replaceSelections(value, &s.cursors, src, multi);
}

fn normalize(c: *Context, text: []const u8, multi: bool) error{OutOfMemory}![]const u8 {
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

const WordClass = enum { whitespace, word, punctuation, non_ascii };

fn class(ch: u8) WordClass {
    if (std.ascii.isWhitespace(ch)) return .whitespace;
    if (std.ascii.isAlphanumeric(ch) or ch == '_') return .word;
    return if (ch < 0x80) .punctuation else .non_ascii;
}

fn step(text: []const u8, at: usize, left: bool, clusters: bool) usize {
    if (clusters) return if (left) grapheme.prev(text, at) else grapheme.next(text, at);
    return if (left) visual.prev(text, at) else visual.next(text, at);
}

fn word(text: []const u8, caret: usize, left: bool, clusters: bool) usize {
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
