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
const motion = @import("text_field_motion.zig");
const indentation = @import("text_field_indent.zig");
const pairs = @import("text_field_pairs.zig");
const clipboard = @import("text_field_clipboard.zig");
const viewport = @import("text_field_viewport.zig");
const Drag = @import("text_field_drag.zig").Drag;
const Bookmarks = @import("text_field_bookmarks.zig").Bookmarks;
const Folds = @import("text_field_folds.zig").Folds;
const Geometry = motion.Geometry;
const replaceSelections = clipboard.replaceSelections;
const pasteClipboard = clipboard.paste;
const linked = @import("text_field_linked.zig");

pub const Options = struct {
    pub const Appearance = @import("editor_appearance.zig").Appearance;
    pub const Indent = indentation.Indent;
    pub const Viewport = viewport.Options;
    pub const Decorations = @import("text_field_decorations.zig").Options;
    pub const max_cursors = editor.max_cursors;
    pub const FoldRegion = @import("text_field_folds.zig").Region;

    /// Stable structural identity. Defaults to `label` for static fields.
    /// Keep this independent from translated text and the field value.
    key: ?[]const u8 = null,
    /// Visible lines; values above one enable newline insertion. Ignored for passwords.
    rows: u16 = 1,
    /// Grow from `rows` to this many visual lines. Enables multiline editing at one row.
    max_rows: ?u16 = null,
    /// Wrap visual lines to the actual field width; single-line and password fields ignore it.
    wrap: bool = false,
    /// Limit soft wrapping to this many columns, even in a wider field.
    wrap_column: ?u16 = null,
    /// Enables code-style Tab, Enter, paste, bracket completion, and comments in a multiline field.
    indent: ?Indent = null,
    /// Language-aware bracket insertion and selection surrounding.
    auto_close_brackets: bool = false,
    auto_surround: bool = false,
    always_treat_brackets_as_autoclosed: bool = false,
    /// Paste clipboard text at the middle-button hit position.
    middle_click_paste: bool = false,
    drag_selection_delay: ?u32 = null,
    bookmarks_label: ?[]const u8 = null,
    folds_label: ?[]const u8 = null,
    fold_regions: []const FoldRegion = &.{},
    /// One-shot navigation to a committed UTF-8 byte boundary in an editable multiline field.
    jump_to: ?usize = null,
    jump_alignment: @import("containers.zig").ListReveal.Alignment = .minimum,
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
    viewport: Viewport = .{},
    decorations: Decorations = .{},
    linked_editing: bool = false,
    /// Committed byte ranges for this revision; an empty slice can use locally rebased ranges.
    linked_ranges: []const editor.Range = &.{},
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
    /// Byte offset under the pointer, excluding the gutter and unoccupied text area.
    hover_offset: ?usize = null,
    composing: bool = false,
    editable: bool = false,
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
    drag: Drag = .none,
    preedit_signature: ?u64 = null,
    motion: visual.Motion = .{},
    paired_at: ?usize = null,
    linked_edit: linked.State = .{},
    bookmarks: Bookmarks = .{},
    folds: Folds = .{},
    bars: viewport.Bars = .{},
    was_focused: bool = false,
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
    const pad = opts.padding orelse m.gap;
    c.key(opts.key orelse label);
    const field = widgets.div(c).wFull().p(pad).clip().rounded(c.theme.radius);
    if (!opts.inset) _ = field.bg(opts.background orelse c.theme.surface);
    defer field.end();
    const hit = field.interact(.{ .name = label, .cursor = if (opts.read_only) .arrow else .text, .focusable = !opts.read_only });
    const middle_paste = multiline and !opts.read_only and opts.middle_click_paste and
        c.input.secondary_pressed == .middle and c.hot == hit.id and c.input.preedit == null and c.input.ime_commit == null;
    if (middle_paste) c.setFocus(hit.id);
    var focused = hit.focused or middle_paste;
    if (multiline and !opts.read_only and opts.indent != null and focused) c.tab_owner = hit.id;
    const s = c.useState(State, hit.id);
    var metrics: visual.Metrics = .{ .text = c.text, .style = c.theme.textStyle(.{
        .size = opts.font_size,
        .mono = opts.mono,
        .font = opts.font,
        .weight = opts.font_weight,
    }), .line_height = opts.line_height, .clusters = multiline };
    const base_line_height = metrics.lineHeight();
    const zoomed = multiline and s.bars.zoom(c, hit.hovered, opts.viewport.scroll, &metrics.style.size);
    if (zoomed) c.changed = true;
    const advance = if (opts.indent != null or opts.wrap_column != null) metrics.width(" ", false) else 0;
    if (multiline) if (opts.indent) |prefs| {
        metrics.style.tab_stop = advance * @as(f32, @floatFromInt(@max(1, prefs.tab_size)));
    };
    const line_height = metrics.lineHeight();
    const before = value.revision;
    if (!multiline or opts.folds_label == null or s.revision != before) s.folds.len = 0;
    if (s.revision != before) {
        s.cursors.reset(value.text().len);
        s.drag = .none;
        s.paired_at = null;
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
    if (!focused or !multi or marked != null or c.input.ime_commit != null) s.cursors.len = 1;
    if (!focused or !c.window_active or opts.read_only or marked != null or c.input.ime_commit != null or c.input.keys().len != 0) s.drag = .none;
    const primary = s.cursors.primary();
    const previous = primary.*;
    var reply: Response = .{ .id = hit.id, .composing = marked != null or c.input.ime_commit != null, .editable = !opts.read_only and !opts.password };
    const rect = c.rectOf(hit.id) orelse types.Rect{ .w = c.size.w };
    const display_opts = if (multiline) opts.viewport else Options.Viewport{};
    const room = @max(0, rect.w - 2 * pad);
    const bookmark_width = Bookmarks.width(if (multiline) opts.bookmarks_label else null, room);
    const fold_width = Bookmarks.width(if (multiline) opts.folds_label else null, room - bookmark_width);
    const numbers = viewport.gutterWidth(metrics, value.text(), display_opts, room - bookmark_width - fold_width);
    const gutter = bookmark_width + fold_width + numbers;
    const minimap = viewport.visibleMinimap(display_opts.minimap, focused, value.text(), rows);
    const minimap_width = @min((room - gutter) / 3, viewport.minimapWidth(metrics, minimap));
    const width = room - gutter - minimap_width;
    const inner_width = @max(0, width - m.stroke);
    const wrap_width = if (opts.wrap_column) |col| @min(inner_width, advance * @as(f32, @floatFromInt(col))) else inner_width;
    if (wrap) c.node(field.index).built_width = rect.w;
    var lines: ?visual.Lines = null;
    var mapped_revision = before;
    if (reply.editable) if (clipboard.applyAccessible(c, hit.id, value, &s.cursors, multiline)) |result| {
        result catch |err| {
            reply.failure = err;
        };
    };
    const geometry: Geometry = .{ .metrics = metrics, .width = wrap_width, .multiline = multiline, .wrap = wrap, .revision = &mapped_revision, .lines = &lines, .folds = &s.folds };
    const link_enabled = opts.linked_editing and reply.editable and focused and c.window_active and c.input.preedit == null and !reply.composing;
    if (!link_enabled) s.linked_edit.len = 0;
    if (focused and !opts.read_only) {
        if (marked == null and s.revision == before and
            c.input.ime_commit == null and
            ((c.input.pressed or c.input.released or c.input.pointer_down) and
                (c.active == hit.id or c.released_active == hit.id) or middle_paste))
        {
            const map = geometry.map(c, value);
            const p = c.input.pointer;
            const y = @max(0, p.y - rect.y - pad + s.scroll.y);
            const row: usize = @intFromFloat(@min(@floor(y / line_height), @as(f32, @floatFromInt(map.rows.len - 1))));
            const caret = map.hit(metrics, row, p.x - rect.x - pad - gutter + s.scroll.x, opts.password);
            if (middle_paste) {
                s.cursors.reset(caret.at);
                s.drag = .none;
                s.paired_at = null;
                pasteClipboard(c, value, &s.cursors, opts.indent, multiline) catch |err| {
                    reply.failure = err;
                };
            }
            if (!middle_paste) s.drag.update(c, value, &s.cursors, caret, if (multiline) opts.drag_selection_delay else null, addCursor(appearance.multi_cursor_modifier, c.input.pointer_mods), rect) catch |err| {
                reply.failure = err;
            };
        }
        edit(c, value, s, geometry, opts, appearance, &reply, before, link_enabled) catch |err| {
            reply.failure = err;
        };
        if (value.revision != before) s.drag = .none;
    }
    if (value.revision != before or reply.composing) s.folds.len = 0;
    const jumped = blk: {
        const at = opts.jump_to orelse break :blk false;
        const text = value.text();
        if (!multiline or !reply.editable or reply.composing or value.revision != before or at > text.len or
            (at < text.len and text[at] & 0xc0 == 0x80)) break :blk false;
        s.cursors.reset(grapheme.floor(text, at));
        s.drag = .none;
        s.paired_at = null;
        focused = true;
        c.setFocus(hit.id);
        if (opts.indent != null) c.tab_owner = hit.id;
        break :blk true;
    };
    s.linked_edit.retain(value, &s.cursors);
    s.revision = value.revision;
    reply.changed = before != value.revision;
    reply.revision = value.revision;
    if ((hit.focused or jumped) and !opts.read_only and !opts.password) {
        reply.selection = .{ .start = primary.anchor, .end = primary.caret };
        const selections = c.alloc().alloc(editor.Range, s.cursors.len) catch @import("context.zig").oom();
        for (selections, s.cursors.slice()) |*r, cur| r.* = .{ .start = cur.anchor, .end = cur.caret };
        reply.selections = selections;
    }
    if (focused or !opts.inset) {
        _ = field.border(if (focused) c.theme.focus else c.theme.border, m.stroke);
    }
    c.node(field.index).semantic = .{ .textbox = .{
        .value = if (opts.password) null else c.alloc().dupe(u8, value.text()) catch @import("context.zig").oom(),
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
    s.folds.reveal(primary.caret);
    const map = s.folds.project(c, if (!opts.password and marked == null and multiline and mapped_revision == value.revision and lines != null)
        .{ .text = display.text, .rows = lines.?.rows }
    else
        visual.Lines.init(c, metrics, display.text, multiline, wrap, wrap_width));
    const visible = if (opts.max_rows != null and !opts.password)
        std.math.clamp(map.rows.len, rows, @max(rows, opts.max_rows.?))
    else
        rows;
    const height = (if (opts.viewport.scroll != null) base_line_height else line_height) * @as(f32, @floatFromInt(visible));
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
    const size: types.Size = .{ .w = width, .h = height };
    const reset = !std.meta.eql(previous, primary.*) or reply.changed or reply.composing;
    if (display_opts.scroll) |prefs| {
        const reveal = focused and (jumped or !s.was_focused or reply.changed or reply.composing or
            zoomed or
            (reset and (!c.input.pressed or prefs.click_reveal)) or
            (prefs.click_reveal and hit.hovered and c.input.pressed));
        s.bars.layout(c, metrics, map, display, size, prefs, &s.scroll, .{
            .hovered = hit.hovered,
            .reveal = reveal,
            .wrapped = wrap,
            .revision = if (marked == null) value.revision else null,
            .jump_alignment = if (jumped) opts.jump_alignment else null,
            .origin = if (jumped) previous.visualCaret() else null,
        });
    }
    s.was_focused = focused;
    const paint: visual.Paint = .{
        .focused = focused and !opts.read_only,
        .viewport = size,
        .appearance = appearance,
        .background = opts.background orelse if (opts.inset) c.theme.background else c.theme.surface,
        .secondary = secondary,
        .motion = &s.motion,
        .reset_blink = reset or c.input.pressed or c.input.text().len != 0,
        .manual_scroll = display_opts.scroll != null,
        .ornaments = if (multiline) blk: {
            var ornaments = opts.decorations;
            if (reply.changed or reply.composing) {
                ornaments.annotations = &.{};
                ornaments.styled_runs = &.{};
                ornaments.document_highlights = null;
            }
            break :blk ornaments;
        } else .{},
    };
    const layout = if (display_opts.scroll == null and gutter == 0 and minimap_width == 0 and !display_opts.sticky.enabled)
        visual.draw(c, metrics, map, display, paint, &s.scroll)
    else blk: {
        const row = widgets.div(c).row().wFull().h(height).gap(0);
        defer row.end();
        if (opts.bookmarks_label) |name| s.bookmarks.draw(c, metrics, map, bookmark_width, height, s.scroll.y, name, !reply.composing);
        if (opts.folds_label) |name| if (!reply.composing) s.folds.draw(c, metrics, map, fold_width, height, s.scroll.y, name, primary.caret, if (reply.changed) &.{} else opts.fold_regions);
        viewport.drawGutter(c, metrics, map, display, display_opts, numbers, height, s.scroll.y, focused);
        const content = widgets.div(c).size(width, height).clip();
        const pos = visual.draw(c, metrics, map, display, paint, &s.scroll);
        if (!reply.composing) viewport.drawStickyScroll(c, metrics, map, display_opts.sticky, size, s.scroll, focused);
        if (display_opts.scroll) |prefs| s.bars.draw(c, size, prefs, &s.scroll, hit.hovered, map, display, secondary);
        content.end();
        if (minimap) |prefs| viewport.drawMinimap(c, metrics, map, display, prefs, .{ .w = minimap_width, .h = height }, &s.scroll, s.bars.max.y);
        break :blk pos;
    };
    if (multiline and hit.hovered and !reply.composing)
        reply.hover_offset = visual.pointerOffset(metrics, map, .{ .x = c.input.pointer.x - rect.x - pad - gutter, .y = c.input.pointer.y - rect.y - pad }, size, s.scroll);
    if (c.pointer_hidden_owner == hit.id and (appearance.hide_mouse == .never or !hit.focused)) c.pointer_hidden_owner = 0;
    // Password fields take committed Unicode only and never render raw preedit.
    if (focused and !opts.password and !opts.read_only) c.reportCaret(field.index, .{
        .x = pad + gutter + std.math.clamp(layout.x, 0, width),
        .y = pad + std.math.clamp(layout.y, 0, @max(0, height - line_height)),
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
    s.folds.len = 0;
    s.revision = value.revision;
    c.changed = true;
}

pub fn selectTextField(c: *Context, field: Response, value: *const editor.EditBuffer, command: @import("editor_cursors.zig").SelectionCommand) bool {
    if (!field.editable or field.composing or field.revision != value.revision) return false;
    const s = c.state.get(State, field.id) orelse return false;
    if (s.revision != value.revision) return false;
    s.cursors.select(value.text(), command);
    s.linked_edit.retain(value, &s.cursors);
    s.drag = .none;
    s.was_focused = false;
    c.setFocus(field.id);
    c.changed = true;
    return true;
}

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
