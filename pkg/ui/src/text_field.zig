//! Retained selection and scrolling over a caller-owned UTF-8 value.
const std = @import("std");
const Context = @import("context.zig").Context;
const widgets = @import("widgets.zig");
const types = @import("types.zig");
const input = @import("input.zig");
const editor = @import("edit_buffer.zig");
const visual = @import("text_field_visual.zig");

pub const Options = struct {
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
    font: @import("text.zig").Font = .{},
};

/// Enter policy for multiline fields. Shift+Enter always inserts a line break.
pub const Submit = enum { standard, enter, modifier_enter };

pub const CompletionKey = enum { up, down, accept, dismiss };

pub const Response = struct {
    id: types.Id = 0,
    /// Current committed byte offsets, only exposed for a focused, editable non-password field.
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
    anchor: usize = 0,
    caret: usize = 0,
    upstream: bool = false,
    revision: ?u64 = null,
    scroll: types.Point = .{},
    preferred_x: ?f32 = null,

    fn range(s: State) editor.Range {
        return .{ .start = @min(s.anchor, s.caret), .end = @max(s.anchor, s.caret) };
    }

    fn move(s: *State, to: usize, extend: bool) void {
        s.caret = to;
        s.upstream = false;
        if (!extend) s.anchor = to;
    }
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
    const metrics: visual.Metrics = .{ .text = c.text, .style = .{
        .size = opts.font_size orelse c.theme.font_size,
        .mono = opts.mono,
        .font = opts.font,
    } };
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
        s.move(value.text().len, false);
        s.preferred_x = null;
    }
    const marked = if (opts.password) null else c.preedit(hit.id);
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
                replace(value, s, .{ .start = 0, .end = value.text().len }, src)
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
            (c.input.pressed or c.input.released or c.input.pointer_down) and
            (c.active == hit.id or c.released_active == hit.id))
        {
            const map = visual.Lines.init(c, metrics, value.text(), multiline, wrap, wrap_width);
            lines = map;
            const p = c.input.pointer;
            const y = @max(0, p.y - rect.y - pad + s.scroll.y);
            const row: usize = @intFromFloat(@min(@floor(y / line_height), @as(f32, @floatFromInt(map.rows.len - 1))));
            const caret = map.hit(metrics, row, p.x - rect.x - pad + s.scroll.x, opts.password);
            s.move(caret.at, !c.input.pressed);
            s.upstream = caret.upstream;
            s.preferred_x = null;
        }
        edit(c, value, s, .{ .metrics = metrics, .width = wrap_width, .multiline = multiline, .wrap = wrap, .revision = &mapped_revision, .lines = &lines }, opts, &reply) catch |err| {
            reply.failure = err;
        };
    }
    s.revision = value.revision;
    reply.changed = before != value.revision;
    reply.revision = value.revision;
    if (hit.focused and !opts.read_only and !opts.password) {
        reply.selection = .{ .start = s.anchor, .end = s.caret };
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
        .caret = .{ .at = s.caret, .upstream = s.upstream },
        .selection = s.range(),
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
            .mono = metrics.style.mono,
            .font = metrics.style.font,
            .color = c.theme.muted,
            .truncate = true,
        });
    };
    const layout = visual.draw(c, metrics, map, display, hit.focused and !opts.read_only, .{ .w = width, .h = height }, &s.scroll);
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
    try replace(value, s, range, text);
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

fn edit(
    c: *Context,
    value: *editor.EditBuffer,
    s: *State,
    geometry: Geometry,
    opts: Options,
    reply: *Response,
) editor.Error!void {
    const multiline = geometry.multiline;
    const metrics = geometry.metrics;
    const ime_commit = c.input.ime_commit != null;
    if (c.input.text().len > 0 and (!reply.composing or ime_commit)) {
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
        const range = s.range();
        if (event.key != .up and event.key != .down) s.preferred_x = null;
        switch (event.key) {
            .enter => {
                if (opts.report_navigation and mods != (input.Mods{})) continue;
                const submit = switch (opts.submit) {
                    .standard => mods.ctrl or !multiline,
                    .modifier_enter => (mods.ctrl and !mods.shift) or !multiline,
                    .enter => !mods.shift or !multiline,
                };
                if (submit) reply.submitted = true else try replace(value, s, range, "\n");
            },
            .left, .right => {
                const left = event.key == .left;
                const dest = if (!mods.shift and range.start != range.end)
                    (if (left) range.start else range.end)
                else if (mods.ctrl)
                    word(text, s.caret, left)
                else if (left) visual.prev(text, s.caret) else visual.next(text, s.caret);
                s.move(dest, mods.shift);
            },
            .home, .end => {
                const home = event.key == .home;
                const map = geometry.map(c, value);
                const row = map.index(s.caret, s.upstream);
                const line = map.range(row);
                const dest = if (home) (if (mods.ctrl) 0 else line.start) else (if (mods.ctrl) text.len else line.end);
                s.move(dest, mods.shift);
                s.upstream = !home and !mods.ctrl and row + 1 < map.rows.len and dest == map.rows[row + 1].start;
            },
            .up, .down => if (multiline) {
                const map = geometry.map(c, value);
                const row = map.index(s.caret, s.upstream);
                const line = map.range(row);
                const x = s.preferred_x orelse metrics.width(text[line.start..@min(s.caret, line.end)], false);
                s.preferred_x = x;
                if (event.key == .up and row == 0) continue;
                if (event.key == .down and row + 1 == map.rows.len) continue;
                const caret = map.hit(metrics, if (event.key == .up) row - 1 else row + 1, x, false);
                s.move(caret.at, mods.shift);
                s.upstream = caret.upstream;
            } else if (opts.report_navigation and mods == (input.Mods{})) {
                reply.navigation = if (event.key == .up) .up else .down;
            },
            .backspace, .delete => {
                var remove = range;
                if (remove.start == remove.end) {
                    if (event.key == .backspace) {
                        remove.start = if (mods.ctrl) word(text, s.caret, true) else visual.prev(text, s.caret);
                    } else {
                        remove.end = if (mods.ctrl) word(text, s.caret, false) else visual.next(text, s.caret);
                    }
                }
                try replace(value, s, remove, "");
            },
            .a => if (mods.ctrl) {
                s.anchor = 0;
                s.caret = text.len;
            },
            .c, .x => if (mods.ctrl and !password and range.start != range.end) {
                if (c.clipboard) |clip| {
                    if (clip.write(text[range.start..range.end]) and event.key == .x) {
                        try replace(value, s, range, "");
                    }
                }
            },
            .v => if (mods.ctrl) {
                if (c.clipboard) |clip| if (clip.read(c.alloc())) |p| {
                    try insert(c, value, s, p, multiline);
                };
            },
            .z => if (mods.ctrl and !mods.shift) {
                if (try value.undo()) |selection| {
                    s.anchor = selection.start;
                    s.upstream = false;
                    s.caret = selection.end;
                }
            },
            else => {},
        }
    }
}

fn copyValue(c: *Context, value: []const u8) []const u8 {
    return c.alloc().dupe(u8, value) catch @import("context.zig").oom();
}

fn replace(
    value: *editor.EditBuffer,
    s: *State,
    range: editor.Range,
    text: []const u8,
) editor.Error!void {
    try value.replace(range, text, .{ .start = s.anchor, .end = s.caret });
    s.move(range.start + text.len, false);
    s.preferred_x = null;
}

fn insert(
    c: *Context,
    value: *editor.EditBuffer,
    s: *State,
    text: []const u8,
    multi: bool,
) editor.Error!void {
    const src = try normalize(c, text, multi);
    if (src.len != 0) try replace(value, s, s.range(), src);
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

fn word(text: []const u8, caret: usize, left: bool) usize {
    var i = caret;
    if (left) {
        while (i > 0 and class(text[visual.prev(text, i)]) == .whitespace) i = visual.prev(text, i);
        if (i == 0) return 0;
        i = visual.prev(text, i);
        const kind = class(text[i]);
        if (kind != .non_ascii) while (i > 0 and class(text[visual.prev(text, i)]) == kind) {
            i = visual.prev(text, i);
        };
    } else if (i < text.len) {
        const kind = class(text[i]);
        if (kind != .whitespace) i = visual.next(text, i);
        if (kind != .non_ascii) while (i < text.len and class(text[i]) == kind) {
            i = visual.next(text, i);
        };
        while (i < text.len and class(text[i]) == .whitespace) i = visual.next(text, i);
    }
    return i;
}
