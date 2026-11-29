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
    password: bool = false,
    /// Hint shown only when the committed and composing values are both empty.
    placeholder: ?[]const u8 = null,
    /// Use the parent surface and omit the resting outline; focus remains visible.
    inset: bool = false,
    background: ?types.Color = null,
    /// Report unmodified vertical arrows in a single-line field, e.g. for a picker.
    report_navigation: bool = false,
    /// Keep the value visible while a pending host operation prevents editing.
    read_only: bool = false,
};

pub const Response = struct {
    changed: bool = false,
    submitted: bool = false,
    navigation: ?enum { up, down } = null,
    failure: ?editor.Error = null,
};

const State = struct {
    anchor: usize = 0,
    caret: usize = 0,
    revision: ?u64 = null,
    scroll: types.Point = .{},
    preferred_x: ?f32 = null,

    fn range(s: State) editor.Range {
        return .{ .start = @min(s.anchor, s.caret), .end = @max(s.anchor, s.caret) };
    }

    fn move(s: *State, to: usize, extend: bool) void {
        s.caret = to;
        if (!extend) s.anchor = to;
    }
};

/// Builds an editable field. `label` is its accessible name, not its identity or value.
/// `opts.key` must remain stable while the field's logical identity remains the same.
/// One field owns editing of `value` while focused; use `setText` for host updates.
/// Enter submits a single line; Ctrl+Enter submits either mode.
/// Never use a secret for `label`. Passwords neither publish values nor copy/cut.
pub fn textField(c: *Context, label: []const u8, value: *editor.EditBuffer, opts: Options) Response {
    const rows = if (opts.password) 1 else @max(1, opts.rows);
    const multiline = rows > 1;
    const m = c.theme.controls;
    const metrics: visual.Metrics = .{ .text = c.text, .style = .{ .size = c.theme.font_size } };
    const pad = m.gap;
    const height = metrics.lineHeight() * @as(f32, @floatFromInt(rows));
    c.key(opts.key orelse label);
    const field = widgets.div(c).wFull().h(height + 2 * pad).p(pad).clip()
        .rounded(c.theme.radius);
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
    var reply: Response = .{};
    const rect = c.rectOf(hit.id) orelse types.Rect{ .w = c.size.w };
    const width = @max(0, rect.w - 2 * pad);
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
            (c.active == hit.id or c.released_active == hit.id))
        {
            const p = c.input.pointer;
            const at = metrics.hit(value.text(), .{
                .x = p.x - rect.x - pad + s.scroll.x,
                .y = p.y - rect.y - pad + s.scroll.y,
            }, opts.password, multiline);
            s.move(at, !c.input.pressed);
            s.preferred_x = null;
        }
        edit(c, value, s, metrics, opts, multiline, marked != null, &reply) catch |err| {
            reply.failure = err;
        };
    }
    s.revision = value.revision;
    reply.changed = before != value.revision;
    if (hit.focused or !opts.inset) {
        _ = field.border(if (hit.focused) c.theme.focus else c.theme.border, m.stroke);
    }
    c.node(field.index).semantic = .{ .textbox = .{
        .value = if (opts.password) null else copyValue(c, value.text()),
        .multiline = multiline,
        .read_only = opts.read_only,
    } };
    if (value.text().len == 0 and marked == null) if (opts.placeholder) |hint| {
        const overlay = widgets.div(c).absolute(0, 0).w(width).h(height);
        defer overlay.end();
        widgets.text(c, hint, .{ .color = c.theme.muted, .truncate = true });
    };
    const layout = visual.draw(c, metrics, .{
        .value = value.text(),
        .caret = s.caret,
        .selection = s.range(),
        .preedit = marked,
        .password = opts.password,
        .multiline = multiline,
        .focused = hit.focused and !opts.read_only,
        .viewport = .{ .w = width, .h = height },
    }, &s.scroll);
    // Password fields take committed Unicode only and never render raw preedit.
    if (hit.focused and !opts.password and !opts.read_only) c.reportCaret(field.index, .{
        .x = pad + layout.x,
        .y = pad + layout.y,
        .w = m.stroke,
        .h = metrics.lineHeight(),
    });
    return reply;
}

fn edit(
    c: *Context,
    value: *editor.EditBuffer,
    s: *State,
    metrics: visual.Metrics,
    opts: Options,
    multiline: bool,
    composing: bool,
    reply: *Response,
) editor.Error!void {
    if (c.input.text().len > 0 and (!composing or c.input.ime_commit != null)) {
        try insert(c, value, s, c.input.text(), multiline);
    }
    if (composing) return;
    const password = opts.password;
    for (c.input.keys()) |event| {
        const mods = event.mods;
        if (mods.alt or mods.super) continue;
        const text = value.text();
        const range = s.range();
        if (event.key != .up and event.key != .down) s.preferred_x = null;
        switch (event.key) {
            .enter => {
                if (opts.report_navigation and c.input.ime_commit != null) continue;
                if (opts.report_navigation and mods != (input.Mods{})) continue;
                if (mods.ctrl or !multiline) {
                    reply.submitted = true;
                } else try replace(value, s, range, "\n");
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
                const line = visual.lineAt(text, s.caret, multiline);
                const dest = if (home) (if (mods.ctrl) 0 else line.start) else (if (mods.ctrl) text.len else line.end);
                s.move(dest, mods.shift);
            },
            .up, .down => if (multiline) {
                const line = visual.lineAt(text, s.caret, true);
                const x = s.preferred_x orelse metrics.width(text[line.start..s.caret], false);
                s.preferred_x = x;
                const at = if (event.key == .up) line.start -| 1 else @min(line.end + 1, text.len);
                if (event.key == .up and line.start == 0) continue;
                if (event.key == .down and line.end == text.len) continue;
                const target = visual.lineAt(text, at, true);
                const column = metrics.offsetAt(text[target.start..target.end], x, false);
                s.move(target.start + column, mods.shift);
            } else if (opts.report_navigation and mods == (input.Mods{}) and
                c.input.ime_commit == null)
            {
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
