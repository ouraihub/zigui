//! Projects caller-owned LSP document annotations into a text field.
const std = @import("std");
const ui = @import("zigui_ui");
const settings = @import("autocode_settings_contract");
const E = settings.editor;
const Language = @import("autocode_language_contract").State;

const State = struct {
    revision: ?u64 = null,
    changed_at: u64 = 0,
    scrolled_at: u64 = 0,
    sent: [3]?u64 = @splat(null),
    diagnostic_serial: ?u64 = null,
    diagnostics_at: u64 = 0,
};

pub fn options(c: *ui.Context, field_parent_id: ui.Id, buffer: *const ui.EditBuffer, prefs: *const E.Settings, lang: ?[]const u8, lsp: *Language, opts: *ui.TextFieldOptions) void {
    const state = c.useState(State, field_parent_id);
    const revision = buffer.revision;
    if (state.revision != revision) state.* = .{ .revision = revision, .changed_at = c.time_ms, .scrolled_at = c.time_ms };
    if (lsp.status != .ready) {
        state.sent = @splat(null);
        return;
    }
    if (c.input.wheel.x != 0 or c.input.wheel.y != 0) {
        if (c.rectOf(field_parent_id)) |rect| if (rect.contains(c.input.pointer)) {
            state.scrolled_at = c.time_ms;
            state.sent[0] = null;
        };
    }
    const composing = c.input.preedit != null or c.input.ime_commit != null;
    const hints_enabled = prefs.flag(.inlay_hints_enabled, lang);
    const colors = prefs.choice(E.DocumentColors, .lsp_document_colors, null);
    const lenses = prefs.choice(E.CodeLens, .code_lens, null);
    const kinds = [_]Language.AssistKind{ .hints, .lenses, .colors };
    const enabled = [_]bool{ hints_enabled, lenses != .off, colors != .none };
    if (composing) return;
    for (kinds, enabled, 0..) |kind, on, index| {
        if (!on) {
            state.sent[index] = null;
            continue;
        }
        if (state.sent[index] != null) continue;
        if (kind == .hints) {
            const due = @max(state.changed_at +| @as(u64, @intFromFloat(prefs.number(.inlay_hints_edit_debounce_ms, lang))), state.scrolled_at +| @as(u64, @intFromFloat(prefs.number(.inlay_hints_scroll_debounce_ms, lang))));
            if (c.time_ms < due) {
                const delay: u32 = @intCast(due - c.time_ms);
                c.frame_after_ms = @min(c.frame_after_ms orelse delay, delay);
                continue;
            }
        }
        const text = buffer.text();
        const last = if (std.mem.lastIndexOfScalar(u8, text, '\n')) |i| i + 1 else 0;
        lsp.document_requests[index] = .{ .kind = kind, .position = .{ .line = 0, .character = 0 }, .revision = revision, .token = c.frame_no, .end = if (kind == .hints) .{ .line = @intCast(std.mem.count(u8, text, "\n")), .character = @intCast(std.unicode.calcUtf16LeLen(text[last..]) catch 0) } else null };
        state.sent[index] = c.frame_no;
    }
    var storage: [256]ui.TextFieldOptions.Decorations.Annotation = undefined;
    const inline_diagnostics = prefs.flag(.diagnostics_inline_enabled, lang);
    var count: usize = 0;
    const publication = lsp.diagnostic_publication;
    const serial = if (publication) |published| published.serial else null;
    if (serial != state.diagnostic_serial) {
        state.diagnostic_serial = serial;
        state.diagnostics_at = c.time_ms;
    }
    if (inline_diagnostics and publication != null and publication.?.revision == revision and lsp.diagnostic_lines.len != 0) {
        const debounce: u32 = @intFromFloat(prefs.number(.diagnostics_inline_update_debounce_ms, lang));
        const due = state.diagnostics_at +| debounce;
        if (c.time_ms < due) {
            const delay: u32 = @intCast(due - c.time_ms);
            c.frame_after_ms = @min(c.frame_after_ms orelse delay, delay);
        } else {
            opts.decorations.diagnostic_padding = prefs.number(.diagnostics_inline_padding, lang);
            opts.decorations.diagnostic_min_column = prefs.number(.diagnostics_inline_min_column, lang);
            count = diagnosticLabels(c, buffer.text(), lsp.diagnostic_lines, &storage);
        }
    }
    for (kinds, enabled, 0..) |kind, on, index| {
        if (!on or (kind == .lenses and lenses == .menu)) continue;
        const result = lsp.document_results[index] orelse continue;
        if (result.request.revision != revision or result.request.kind != kind or result.request.token != state.sent[index]) continue;
        for (result.annotations) |annotation| {
            if (count == storage.len) break;
            if (kind == .hints and !showHint(prefs, annotation, lang)) continue;
            const start = offset(buffer.text(), annotation.range.start) orelse continue;
            const end = offset(buffer.text(), annotation.range.end) orelse continue;
            if (end < start) continue;
            const copied = if (annotation.text.len == 0) "" else c.alloc().dupe(u8, annotation.text) catch @panic("out of memory");
            storage[count] = .{ .range = .{ .start = start, .end = end }, .text = copied, .color = annotation.color };
            count += 1;
        }
    }
    opts.decorations.annotations = if (count == 0) &.{} else c.alloc().dupe(ui.TextFieldOptions.Decorations.Annotation, storage[0..count]) catch @panic("out of memory");
    opts.decorations.inlay_background = hints_enabled and prefs.flag(.inlay_hints_show_background, lang);
    opts.decorations.document_colors = switch (colors) {
        .none => .none,
        .inlay => .inlay,
        .border => .border,
        .background => .background,
    };
}

fn diagnosticLabels(c: *ui.Context, text: []const u8, diagnostics: []const Language.Diagnostic, storage: []ui.TextFieldOptions.Decorations.Annotation) usize {
    var count: usize = 0;
    var line: u32 = 0;
    var end = std.mem.indexOfScalar(u8, text, '\n') orelse text.len;
    var labeled: ?u32 = null;
    // The controller orders by source line, then most severe first.
    for (diagnostics) |item| {
        if (count == storage.len) break;
        if (item.line == labeled or item.message.len == 0) continue;
        while (line < item.line) : (line += 1) {
            if (end == text.len) return count;
            end = std.mem.indexOfScalarPos(u8, text, end + 1, '\n') orelse text.len;
        }
        const at = if (end < text.len and end > 0 and text[end - 1] == '\r') end - 1 else end;
        const label = c.alloc().dupe(u8, item.message) catch @panic("out of memory");
        storage[count] = .{
            .range = .{ .start = at, .end = at },
            .text = label,
            .diagnostic_color = switch (item.severity) {
                .@"error" => c.theme.accent_pressed,
                .warning => c.theme.accent,
                else => c.theme.muted,
            },
        };
        count += 1;
        labeled = item.line;
    }
    return count;
}

pub fn lensMenu(c: *ui.Context, label: []const u8, field_parent_id: ui.Id, revision: u64, lsp: *const Language) void {
    const state = c.useState(State, field_parent_id);
    const result = lsp.document_results[1] orelse return;
    if (result.request.revision != revision or result.request.token != state.sent[1] or result.annotations.len == 0) return;
    c.key("code-lens-anchor");
    const anchor = ui.div(c).itemsStart();
    defer anchor.end();
    const open = &c.useState(struct { open: bool = false }, anchor.id()).open;
    if (ui.button(c, label, .{}).clicked) open.* = !open.*;
    const menu = ui.menu(c, "code-lens-list", open, anchor.id(), .{ .w = 360, .h = 180 }) orelse return;
    defer menu.end();
    menu.setName(label);
    const list = ui.scrollArea(c, "code-lens-titles", 160);
    defer list.end();
    for (result.annotations) |item| if (item.text.len != 0) {
        ui.textf(c, .{ .truncate = true }, "{d}: {s}", .{ @as(u64, item.range.start.line) + 1, item.text });
    };
}

fn showHint(prefs: *const E.Settings, annotation: Language.Annotation, lang: ?[]const u8) bool {
    return switch (annotation.hint) {
        .type => prefs.flag(.inlay_hints_show_type_hints, lang),
        .parameter => prefs.flag(.inlay_hints_show_parameter_hints, lang),
        .other => prefs.flag(.inlay_hints_show_other_hints, lang),
    };
}

fn offset(text: []const u8, p: Language.Position) ?usize {
    var line: u32 = 0;
    var at: usize = 0;
    while (line < p.line) {
        at = std.mem.indexOfScalarPos(u8, text, at, '\n') orelse return null;
        at += 1;
        line += 1;
    }
    const end = std.mem.indexOfScalarPos(u8, text, at, '\n') orelse text.len;
    var utf16: u32 = 0;
    var i = at;
    while (i < end and utf16 < p.character) {
        const n = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        utf16 += @intCast(std.unicode.calcUtf16LeLen(text[i..@min(end, i + n)]) catch 1);
        i += n;
    }
    return if (utf16 == p.character and i <= end) i else null;
}

test "annotation offset handles UTF16 columns" {
    try std.testing.expectEqual(@as(?usize, 5), offset("😀 x", .{ .line = 0, .character = 3 }));
}

test "inline diagnostic labels wait for publication debounce and match the buffer revision" {
    const t = std.testing;
    const Model = struct {
        buffer: ui.EditBuffer,
        prefs: E.Settings = .{},
        lsp: Language = .{ .status = .ready },
        opts: ui.TextFieldOptions = .{},

        fn draw(self: *@This(), c: *ui.Context) void {
            const parent = ui.div(c);
            defer parent.end();
            self.opts = .{};
            options(c, parent.id(), &self.buffer, &self.prefs, null, &self.lsp, &self.opts);
        }
    };
    var model: Model = .{ .buffer = ui.EditBuffer.init(t.allocator) };
    defer model.buffer.deinit();
    try model.buffer.setText("abc\r\nsecond line");
    model.prefs.global[@backingInt(E.Id.diagnostics_inline_enabled)] = .{ .flag = true };
    model.prefs.global[@backingInt(E.Id.diagnostics_inline_update_debounce_ms)] = .{ .number = 100 };
    model.prefs.global[@backingInt(E.Id.diagnostics_inline_padding)] = .{ .number = 3 };
    model.prefs.global[@backingInt(E.Id.diagnostics_inline_min_column)] = .{ .number = 12 };
    model.lsp.diagnostic_publication = .{ .serial = 1, .revision = model.buffer.revision };
    model.lsp.diagnostic_lines = &.{
        .{ .line = 0, .severity = .@"error", .message = "error" },
        .{ .line = 0, .severity = .warning, .message = "warning" },
    };
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 400, .h = 200 } });
    defer tester.deinit();
    const view = ui.View.init(&model, Model.draw);
    tester.ctx.time_ms = 1000;
    tester.frame(view);
    try t.expectEqual(@as(usize, 0), model.opts.decorations.annotations.len);
    tester.ctx.time_ms = 1050;
    model.lsp.diagnostic_publication.?.serial += 1;
    tester.frame(view);
    tester.ctx.time_ms = 1100;
    tester.frame(view);
    try t.expectEqual(@as(usize, 0), model.opts.decorations.annotations.len);
    tester.ctx.time_ms = 1150;
    tester.frame(view);
    try t.expectEqual(@as(usize, 1), model.opts.decorations.annotations.len);
    try t.expectEqual(@as(usize, 3), model.opts.decorations.annotations[0].range.start);
    try t.expectEqualStrings("error", model.opts.decorations.annotations[0].text);
    try t.expectEqual(@as(f32, 3), model.opts.decorations.diagnostic_padding);
    try t.expectEqual(@as(f32, 12), model.opts.decorations.diagnostic_min_column);
    try model.buffer.setText("new revision");
    tester.frame(view);
    try t.expectEqual(@as(usize, 0), model.opts.decorations.annotations.len);
}
