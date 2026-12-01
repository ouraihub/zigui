//! Projects revision-matched, same-document LSP results into the draft editor.
const std = @import("std");
const ui = @import("zigui_ui");
const settings = @import("autocode_settings_contract");
const E = settings.editor;
const Language = @import("autocode_language_contract").State;
const Options = ui.TextFieldOptions;
const Run = Options.Decorations.StyledRun;
const Semantic = enum { off, combined, full };
const OnOff = enum { off, on };
const State = struct {
    revision: ?u64 = null,
    sent: [Language.document_count]?u64 = @splat(null),
    caret: ?usize = null,
    caret_position: ?Language.Position = null,
    caret_since: u64 = 0,
    jump: ?struct { byte: usize, frame: u64 } = null,
    outlined: ?u64 = null,
    open: bool = false,
};

fn stateFor(c: *ui.Context, parent: ui.Id, revision: u64) *State {
    // The parent box already owns the unrelated editor annotations' state.
    const state = c.useState(State, parent ^ 0xa888_714b_f8e3_8431);
    if (state.revision != revision) state.* = .{ .revision = revision };
    return state;
}

fn request(state: *State, lsp: *Language, kind: Language.AssistKind, pos: Language.Position, frame: u64) void {
    const slot = Language.documentIndex(kind).?;
    if (state.sent[slot] != null) return;
    lsp.document_requests[slot] = .{ .kind = kind, .position = pos, .revision = state.revision.?, .token = frame };
    state.sent[slot] = frame;
}

fn response(state: *const State, lsp: *const Language, kind: Language.AssistKind) []const Language.Annotation {
    if (lsp.status != .ready) return &.{};
    const slot = Language.documentIndex(kind).?;
    const result = lsp.document_results[slot] orelse return &.{};
    if (kind == .highlights and !std.meta.eql(@as(?Language.Position, result.request.position), state.caret_position)) return &.{};
    return if (result.request.kind == kind and result.request.revision == state.revision and
        result.request.token == state.sent[slot]) result.annotations else &.{};
}

fn composing(c: *const ui.Context) bool {
    return c.input.preedit != null or c.input.ime_commit != null;
}

pub fn options(c: *ui.Context, field_parent_id: ui.Id, buffer: *const ui.EditBuffer, prefs: *const E.Settings, lang: ?[]const u8, lsp: *Language, opts: *Options, source_spans: []const settings.HighlightSpan, syntax: *const settings.SyntaxPalette) void {
    const state = stateFor(c, field_parent_id, buffer.revision);
    const semantic = prefs.choice(Semantic, .semantic_tokens, lang);
    const active = lsp.status == .ready and !opts.read_only and !opts.password;
    const fold = active and opts.folds_label != null and prefs.choice(OnOff, .document_folding_ranges, lang) == .on;
    const symbols = active and prefs.choice(OnOff, .document_symbols, lang) == .on;
    const kinds: [3]Language.AssistKind = .{ .folds, .symbols, .semantic };
    const enabled = [_]bool{ fold, symbols, active and semantic != .off };
    for (kinds, enabled) |kind, on| {
        const slot = Language.documentIndex(kind).?;
        if (!on) {
            state.sent[slot] = null;
            lsp.document_requests[slot] = null;
        } else if (!composing(c)) request(state, lsp, kind, .{}, c.frame_no);
    }
    if (!active) clearHighlight(state, lsp);
    if (!symbols) {
        state.jump = null;
        state.open = false;
    }
    if (composing(c)) return;
    if (state.jump) |jump| if (jump.frame != c.frame_no) {
        opts.jump_to = jump.byte;
        state.jump = null;
    };

    const tokens = if (enabled[2]) response(state, lsp, .semantic) else &.{};
    const folds = if (fold) response(state, lsp, .folds) else &.{};
    const matches = if (active and state.caret != null and c.window_active) response(state, lsp, .highlights) else &.{};
    const a = c.alloc();
    const text = buffer.text();
    const doc: Document = .{ .text = text, .starts = if (tokens.len + folds.len + matches.len == 0) &.{} else lineStarts(a, text) };
    if (folds.len != 0) opts.fold_regions = foldRegions(a, doc, folds);
    if (matches.len != 0) {
        var ranges: std.ArrayList(ui.EditRange) = .empty;
        for (matches) |m| {
            const r = doc.range(m.range) orelse continue;
            if (r.end > r.start) ranges.append(a, r) catch oom();
        }
        opts.decorations.document_highlights = .{ .caret = state.caret.?, .ranges = ranges.items };
    }
    opts.decorations.styled_runs = switch (semantic) {
        .off => syntaxRuns(a, text, source_spans, syntax),
        // Full uses semantic colors only; uncovered bytes use normal editor text.
        .full => semanticRuns(a, doc, tokens, syntax, c.theme.text, true),
        .combined => overlay(a, syntaxRuns(a, text, source_spans, syntax), semanticRuns(a, doc, tokens, syntax, c.theme.text, false)),
    };
}

pub fn afterField(c: *ui.Context, outline_label: []const u8, field_parent_id: ui.Id, reply: ui.TextFieldResponse, buffer: *const ui.EditBuffer, prefs: *const E.Settings, lang: ?[]const u8, lsp: *Language) void {
    const state = stateFor(c, field_parent_id, buffer.revision);
    if (lsp.status != .ready or !reply.editable or reply.composing or !c.window_active or c.focus != reply.id or reply.revision != buffer.revision) {
        clearHighlight(state, lsp);
    } else if (reply.selection) |selection| {
        const at = selection.end;
        if (state.caret != at) {
            clearHighlight(state, lsp);
            state.caret = at;
            state.caret_since = c.time_ms;
        }
        const debounce: u64 = @intFromFloat(prefs.number(.lsp_highlight_debounce, null));
        const due = state.caret_since +| debounce;
        if (c.time_ms < due) {
            const delay: u32 = @intCast(due - c.time_ms);
            c.frame_after_ms = @min(c.frame_after_ms orelse delay, delay);
        } else if (state.sent[Language.documentIndex(.highlights).?] == null) {
            if (position(buffer.text(), at)) |pos| {
                state.caret_position = pos;
                request(state, lsp, .highlights, pos, c.frame_no);
            }
        }
    } else clearHighlight(state, lsp);
    if (reply.editable and !reply.composing and !reply.changed and state.outlined != c.frame_no)
        _ = outline(c, outline_label, field_parent_id, buffer, prefs, lang, lsp);
}

fn clearHighlight(state: *State, lsp: *Language) void {
    const slot = Language.documentIndex(.highlights).?;
    state.caret = null;
    state.caret_position = null;
    state.sent[slot] = null;
    lsp.document_requests[slot] = null;
}

/// Optional placement above the field; returns the height to reserve.
pub fn outline(c: *ui.Context, label: []const u8, field_parent_id: ui.Id, buffer: *const ui.EditBuffer, prefs: *const E.Settings, lang: ?[]const u8, lsp: *Language) f32 {
    const state = stateFor(c, field_parent_id, buffer.revision);
    state.outlined = c.frame_no;
    if (prefs.choice(OnOff, .document_symbols, lang) != .on) return 0;
    const symbols = response(state, lsp, .symbols);
    if (symbols.len == 0 or composing(c)) return 0;
    const a = c.alloc();
    const doc: Document = .{ .text = buffer.text(), .starts = lineStarts(a, buffer.text()) };
    // Avoid showing an empty control for malformed symbols.
    for (symbols) |item| {
        if (item.text.len != 0 and doc.range(item.range) != null) break;
    } else return 0;
    const height = 1.5 * c.theme.font_size + 2 * c.theme.controls.button_pad_y;
    c.key("document-outline-anchor");
    const anchor = ui.div(c).h(height).itemsStart();
    defer anchor.end();
    if (ui.button(c, label, .{ .height = height }).clicked) state.open = !state.open;
    const menu = ui.menu(c, "document-outline-menu", &state.open, anchor.id(), .{ .w = 360, .h = 230 }) orelse return height;
    defer menu.end();
    menu.setName(label);
    const list = ui.scrollArea(c, "document-symbols", 200);
    defer list.end();
    for (symbols, 0..) |item, i| {
        if (item.text.len == 0) continue;
        const range = doc.range(item.range) orelse continue;
        const key = a.print("symbol-{d}", .{i}) catch oom();
        const title = a.print("{d}: {s}", .{ @as(u64, item.range.start.line) + 1, item.text }) catch oom();
        if (ui.button(c, title, .{ .key = key, .variant = .ghost, .truncate = true }).clicked) {
            state.jump = .{ .byte = range.start, .frame = c.frame_no };
            menu.dismiss();
        }
    }
    return height;
}

const Document = struct {
    text: []const u8,
    starts: []const usize,

    fn offset(d: Document, pos: Language.Position) ?usize {
        if (pos.line >= d.starts.len) return null;
        const start = d.starts[pos.line];
        var end = if (pos.line + 1 < d.starts.len) d.starts[pos.line + 1] - 1 else d.text.len;
        if (end > start and end < d.text.len and d.text[end - 1] == '\r') end -= 1;
        var byte = start;
        var units = pos.character;
        while (units != 0 and byte < end) {
            const n = std.unicode.utf8ByteSequenceLength(d.text[byte]) catch return null;
            const width: u32 = if (n == 4) 2 else 1;
            if (n > end - byte or width > units) return null;
            units -= width;
            byte += n;
        }
        return if (units == 0) byte else null;
    }

    fn range(d: Document, r: Language.Range) ?ui.EditRange {
        const start = d.offset(r.start) orelse return null;
        const end = d.offset(r.end) orelse return null;
        return if (start <= end) .{ .start = start, .end = end } else null;
    }
};

fn lineStarts(a: std.mem.Allocator, text: []const u8) []const usize {
    const starts = a.alloc(usize, 1 + std.mem.count(u8, text, "\n")) catch oom();
    starts[0] = 0;
    var at: usize = 0;
    for (starts[1..]) |*start| {
        at = std.mem.indexOfScalarPos(u8, text, at, '\n').? + 1;
        start.* = at;
    }
    return starts;
}

fn position(text: []const u8, at: usize) ?Language.Position {
    if (at > text.len or (at < text.len and text[at] & 0xc0 == 0x80)) return null;
    var prefix = text[0..at];
    if (at < text.len and text[at] == '\n' and std.mem.endsWith(u8, prefix, "\r")) prefix = prefix[0 .. prefix.len - 1];
    const start = if (std.mem.lastIndexOfScalar(u8, prefix, '\n')) |i| i + 1 else 0;
    return .{
        .line = std.math.cast(u32, std.mem.count(u8, prefix, "\n")) orelse return null,
        .character = std.math.cast(u32, std.unicode.calcUtf16LeLen(prefix[start..]) catch return null) orelse return null,
    };
}

fn foldRegions(a: std.mem.Allocator, doc: Document, items: []const Language.Annotation) []const Options.FoldRegion {
    var regions: std.ArrayList(Options.FoldRegion) = .empty;
    for (items) |item| {
        const first = item.range.start.line;
        const last = item.range.end.line;
        if (first >= last or doc.range(item.range) == null) continue;
        const start = doc.starts[first + 1];
        // The exclusive bound includes the caret and possible empty row at EOF.
        const end = if (last + 1 < doc.starts.len) doc.starts[last + 1] else doc.text.len + 1;
        regions.append(a, .{ .header = doc.starts[first], .hidden = .{ .start = start, .end = end } }) catch oom();
    }
    std.mem.sort(Options.FoldRegion, regions.items, {}, struct {
        fn lessThan(_: void, a_region: Options.FoldRegion, b_region: Options.FoldRegion) bool {
            return if (a_region.header == b_region.header) a_region.hidden.end > b_region.hidden.end else a_region.header < b_region.header;
        }
    }.lessThan);
    return regions.items;
}

fn syntaxRuns(a: std.mem.Allocator, text: []const u8, spans: []const settings.HighlightSpan, palette: *const settings.SyntaxPalette) []const Run {
    var out: std.ArrayList(Run) = .empty;
    var end: usize = 0;
    for (spans) |span| {
        if (span.start < end or span.end > text.len or span.start >= span.end or
            text[span.start] & 0xc0 == 0x80 or (span.end < text.len and text[span.end] & 0xc0 == 0x80)) continue;
        const color = palette.color(span.scope) orelse continue;
        append(a, &out, span.start, span.end, color);
        end = span.end;
    }
    return out.items;
}

fn semanticRuns(a: std.mem.Allocator, doc: Document, items: []const Language.Annotation, palette: *const settings.SyntaxPalette, text_color: ui.Color, full: bool) []const Run {
    var out: std.ArrayList(Run) = .empty;
    var end: usize = 0;
    for (items) |item| {
        const kind = item.semantic orelse continue;
        if (item.range.start.line != item.range.end.line) continue;
        const r = doc.range(item.range) orelse continue;
        if (r.start < end or r.start >= r.end) continue;
        const scope = switch (kind) {
            .namespace => "type.namespace",
            .parameter => "variable.parameter",
            else => @tagName(kind),
        };
        const color = palette.color(scope) orelse switch (kind) {
            .parameter, .variable => if (full) text_color else continue,
            .other => continue,
            else => text_color,
        };
        append(a, &out, r.start, r.end, color);
        end = r.end;
    }
    return out.items;
}

/// The Tree-sitter base remains visible everywhere except under a colored semantic token.
fn overlay(a: std.mem.Allocator, base: []const Run, top: []const Run) []const Run {
    if (top.len == 0) return base;
    if (base.len == 0) return top;
    var out: std.ArrayList(Run) = .empty;
    var i: usize = 0;
    var at = base[0].range.start;
    for (top) |run| {
        while (i < base.len and at < run.range.start) {
            append(a, &out, at, @min(base[i].range.end, run.range.start), base[i].color);
            if (base[i].range.end > run.range.start) break;
            i += 1;
            if (i < base.len) at = base[i].range.start;
        }
        out.append(a, run) catch oom();
        while (i < base.len and base[i].range.end <= run.range.end) i += 1;
        if (i < base.len) at = @max(base[i].range.start, run.range.end);
    }
    if (i < base.len) {
        append(a, &out, at, base[i].range.end, base[i].color);
        out.appendSlice(a, base[i + 1 ..]) catch oom();
    }
    return out.items;
}

fn append(a: std.mem.Allocator, runs: *std.ArrayList(Run), start: usize, end: usize, color: ui.Color) void {
    if (start < end) runs.append(a, .{ .range = .{ .start = start, .end = end }, .color = color }) catch oom();
}

fn oom() noreturn {
    @panic("document editor: out of memory");
}

test "document projection checks UTF-16 boundaries and inclusive folding lines" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = "a😀\r\nbody\r\nlast";
    const doc: Document = .{ .text = text, .starts = lineStarts(a, text) };
    try t.expectEqual(@as(?usize, 5), doc.offset(.{ .character = 3 }));
    try t.expectEqual(@as(?usize, null), doc.offset(.{ .character = 2 }));
    try t.expectEqual(@as(?usize, null), doc.offset(.{ .character = 4 }));
    const ranges = foldRegions(a, doc, &.{ .{ .range = .{ .start = .{}, .end = .{ .line = 9 } } }, .{ .range = .{ .start = .{}, .end = .{ .line = 1 } } } });
    try t.expectEqual(@as(usize, 1), ranges.len);
    try t.expectEqualStrings("body\r\n", text[ranges[0].hidden.start..ranges[0].hidden.end]);
}

test "combined semantic tokens overlay the Tree-sitter base without losing its gaps" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = syntaxRuns(a, " abcdefg ", &.{.{ .start = 1, .end = 8, .scope = "string" }}, &.{});
    const text = " abcdefg ";
    const doc: Document = .{ .text = text, .starts = &.{0} };
    const top = semanticRuns(a, doc, &.{
        .{ .range = .{ .start = .{ .character = 3 }, .end = .{ .character = 6 } }, .semantic = .function },
        .{ .range = .{ .start = .{ .character = 7 }, .end = .{ .character = 12 } }, .semantic = .keyword },
    }, &.{}, .black, false);
    try t.expectEqual(@as(usize, 1), top.len);
    try t.expectEqualDeep(@as([]const Run, &.{
        .{ .range = .{ .start = 1, .end = 3 }, .color = base[0].color },
        top[0],
        .{ .range = .{ .start = 6, .end = 8 }, .color = base[0].color },
    }), overlay(a, base, top));
}

test "outline jumps in the current editor and ignores stale highlight results" {
    const t = std.testing;
    const symbols = Language.documentIndex(.symbols).?;
    const highlights = Language.documentIndex(.highlights).?;
    const Model = struct {
        buffer: ui.EditBuffer,
        prefs: E.Settings = .{},
        lsp: Language = .{ .status = .ready },
        selection: ?ui.EditRange = null,
        highlighted: bool = false,

        fn draw(self: *@This(), c: *ui.Context) void {
            const parent = ui.div(c);
            defer parent.end();
            _ = outline(c, "Outline", parent.id(), &self.buffer, &self.prefs, null, &self.lsp);
            var opts: Options = .{ .rows = 3 };
            options(c, parent.id(), &self.buffer, &self.prefs, null, &self.lsp, &opts, &.{}, &.{});
            self.highlighted = opts.decorations.document_highlights != null;
            const field = ui.textField(c, "Editor", &self.buffer, opts);
            self.selection = field.selection;
            afterField(c, "Outline", parent.id(), field, &self.buffer, &self.prefs, null, &self.lsp);
        }
    };
    var model: Model = .{ .buffer = ui.EditBuffer.init(t.allocator) };
    defer model.buffer.deinit();
    try model.buffer.setText("first\n😀body");
    const range: Language.Range = .{ .start = .{ .line = 1, .character = 2 }, .end = .{ .line = 1, .character = 6 } };
    model.prefs.global[@backingInt(E.Id.document_symbols)] = .{ .choice = 1 };
    model.prefs.global[@backingInt(E.Id.lsp_highlight_debounce)] = .{ .number = 0 };
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 500, .h = 400 } });
    defer tester.deinit();
    const view = ui.View.init(&model, Model.draw);
    tester.frame(view);
    model.lsp.document_results[symbols] = .{ .request = model.lsp.document_requests[symbols].?, .annotations = &.{.{ .range = range, .text = "body" }} };
    tester.frame(view);
    try tester.click("Outline");
    try tester.click("2: body");
    tester.frame(view);
    try t.expectEqual(@as(usize, 10), model.selection.?.end);
    const query = model.lsp.document_requests[highlights].?;
    try t.expectEqualDeep(range.start, query.position);
    model.lsp.document_results[highlights] = .{ .request = query, .annotations = &.{.{ .range = range }} };
    tester.frame(view);
    try t.expect(model.highlighted);
    try model.buffer.setText("changed");
    tester.frame(view);
    try t.expect(!model.highlighted);
}
