//! Editor-local word completion and committed LSP completion requests.
const std = @import("std");
const ui = @import("zigui_ui");
const settings = @import("autocode_settings_contract");
const Language = @import("autocode_language_contract").State;
const Locale = @import("autocode_i18n").Locale;

const E = settings.editor;
const max_items = 128;

pub const State = struct {
    popup: ui.CompletionState = .{},
    request: ?Language.AssistRequest = null,
    request_started_ms: ?u64 = null,
    accepted: bool = false,
    active: bool = false,
    active_revision: u64 = 0,
    active_caret: usize = 0,

    pub fn reset(self: *State) void {
        self.* = .{};
    }
};

/// Builds editor completions. `accepted` reports a completion accepted this frame;
/// the void API keeps this usable as a workspace side-effect hook.
pub fn draw(
    self: *State,
    c: *ui.Context,
    locale: Locale,
    field: ui.TextFieldResponse,
    buffer: *ui.EditBuffer,
    prefs: *const E.Settings,
    lang: ?[]const u8,
    lsp: *Language,
    system_auto_hide_scrollbars: bool,
) void {
    self.accepted = false;
    if (field.failure != null or field.composing or !c.window_active or field.revision != buffer.revision or
        field.selection == null or field.selections.len != 1 or field.completion == .dismiss)
    {
        self.reset();
        return;
    }
    const selection = field.selection.?;
    if (selection.start != selection.end) {
        self.reset();
        return;
    }
    const caret = selection.end;
    const text = buffer.text();
    if (caret > text.len or (caret < text.len and text[caret] & 0xc0 == 0x80)) {
        self.reset();
        return;
    }
    const query = wordAt(text, caret);
    const explicit = c.input.keyPressed(.space, .{ .ctrl = true });
    const typed = c.input.text();
    const trigger_char = typed.len == 1 and isCompletionCharacter(typed[0]);
    const automatic = prefs.flag(.show_completions_on_input, lang) and field.changed and trigger_char;
    const requested = explicit or automatic;
    if (requested) {
        self.active = true;
        self.active_revision = field.revision;
        self.active_caret = caret;
        self.request = null;
        self.request_started_ms = null;
    }
    if (!self.active or self.active_revision != field.revision or self.active_caret != caret) {
        self.reset();
        return;
    }
    if (!prefs.flag(.completions_lsp, lang) or lsp.status != .ready) {
        self.request = null;
        self.request_started_ms = null;
    } else if (requested and lsp.assist_request == null) {
        const request = Language.AssistRequest{
            .kind = .completion,
            .position = position(text, caret),
            .revision = field.revision,
            .token = c.frame_no,
        };
        lsp.assist_request = request;
        self.request = request;
        self.request_started_ms = c.time_ms;
    }
    const server = completionResult(self, c, lsp, prefs.number(.completions_lsp_fetch_timeout_ms, lang));

    var items: [max_items]ui.CompletionItem = undefined;
    var count: usize = 0;
    const words_mode = prefs.choice(E.WordsCompletion, .completions_words, lang);
    for (server[0..@min(server.len, items.len)], 0..) |item, i| {
        items[i] = .{
            .key = c.alloc().print("{d}:{s}", .{ i, item.label }) catch @panic("out of memory"),
            .label = c.alloc().dupe(u8, item.label) catch @panic("out of memory"),
            .insert = item.insert,
            .detail = c.alloc().dupe(u8, item.detail) catch @panic("out of memory"),
            .documentation = if (prefs.flag(.show_completion_documentation, lang))
                c.alloc().dupe(u8, item.documentation) catch @panic("out of memory")
            else
                "",
            .kind = item.kind,
        };
        count += 1;
    }
    const first_local = count;
    if (query.len != 0 and (std.unicode.utf8CountCodepoints(query) catch 0) >= minLength(prefs, lang) and
        (words_mode == .enabled or (words_mode == .fallback and server.len == 0))) count = localWords(text, query, &items, count);
    // Local labels borrow the edit buffer; accepting a suggestion can reallocate it this frame.
    for (items[first_local..count]) |*item| {
        item.label = c.alloc().dupe(u8, item.label) catch @panic("out of memory");
        item.key = item.label;
    }
    if (count == 0) return;
    const rect = caretRect(c, field) orelse return;
    self.popup.scrollbar = switch (prefs.choice(E.ShowScrollbar, .completion_menu_scrollbar, null)) {
        .always => .always,
        .never => .never,
        .auto => .hover,
        .system => if (system_auto_hide_scrollbars) .hover else .always,
    };
    self.popup.detail_right = prefs.choice(E.DetailAlignment, .completion_detail_alignment, null) == .right;
    self.popup.show_kind = prefs.choice(E.ItemKind, .completion_menu_item_kind, null) == .symbol;
    const picked = ui.completionPopupAt(c, "editor-completions", title(locale), "", field.id, rect, field, items[0..count], &self.popup) orelse return;
    if (picked >= count) return;
    const item = items[picked];
    const insert = if (item.insert.len != 0) item.insert else item.label;
    const start = caret - query.len;
    const mode = if (picked < first_local) prefs.choice(E.LspInsertMode, .completions_lsp_insert_mode, lang) else .insert;
    const end = completionEnd(text, start, caret, insert, mode);
    const range: ui.EditRange = .{ .start = start, .end = end };
    ui.replaceCompletion(c, field, buffer, range, insert) catch |err| {
        // The widget also requires grapheme boundaries, which need not coincide with token boundaries.
        if (err != error.InvalidRange or end == caret) return;
        ui.replaceCompletion(c, field, buffer, .{ .start = start, .end = caret }, insert) catch return;
    };
    self.reset();
    self.accepted = true;
    self.active_caret = range.start + insert.len;
}

fn title(locale: Locale) []const u8 {
    return if (locale == .zh_cn) "补全" else "Completions";
}

fn minLength(prefs: *const E.Settings, lang: ?[]const u8) usize {
    return @intFromFloat(@max(0, prefs.number(.completions_words_min_length, lang)));
}

fn isCompletionCharacter(ch: u8) bool {
    return ch != '(' and ch != ',' and !std.ascii.isWhitespace(ch);
}

fn wordAt(text: []const u8, caret: usize) []const u8 {
    var start = caret;
    while (start > 0 and wordByte(text[start - 1])) start -= 1;
    return text[start..caret];
}

fn wordByte(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_' or ch >= 0x80;
}

fn localWords(text: []const u8, query: []const u8, out: []ui.CompletionItem, initial: usize) usize {
    var count = initial;
    var i: usize = 0;
    while (i < text.len and count < out.len) {
        while (i < text.len and !wordByte(text[i])) i += 1;
        const start = i;
        while (i < text.len and wordByte(text[i])) i += 1;
        if (i == start) continue;
        const word = text[start..i];
        if (word.len <= query.len or !std.ascii.startsWithIgnoreCase(word, query) or std.mem.eql(u8, word, query)) continue;
        var duplicate = false;
        for (out[0..count]) |item| {
            if (std.mem.eql(u8, item.label, word)) duplicate = true;
        }
        if (duplicate) continue;
        out[count] = .{ .key = word, .label = word };
        count += 1;
    }
    return count;
}

fn completionResult(self: *State, c: *ui.Context, lsp: *const Language, timeout_ms: f32) []const Language.Completion {
    const request = self.request orelse return &.{};
    const result = lsp.assist_result;
    const matches = result != null and std.meta.eql(result.?.request, request);
    if (self.request_started_ms) |started| {
        if (timeout_ms > 0) {
            // time_ms is the platform's monotonic frame clock (GetTickCount64 on Windows).
            const timeout: u64 = @intFromFloat(timeout_ms);
            const elapsed = c.time_ms -| started;
            if (elapsed >= timeout) {
                self.request = null;
                self.request_started_ms = null;
                return &.{};
            }
            if (!matches) {
                const delay: u32 = @intCast(@min(timeout - elapsed, std.math.maxInt(u32)));
                c.frame_after_ms = @min(c.frame_after_ms orelse delay, delay);
            }
        }
        if (matches) self.request_started_ms = null;
    }
    return if (matches) result.?.items else &.{};
}

fn completionEnd(text: []const u8, start: usize, caret: usize, insert: []const u8, mode: E.LspInsertMode) usize {
    if (mode == .insert) return caret;
    var end = caret;
    // ASCII delimiters cannot be UTF-8 continuation bytes. Preserve the same word rule as wordAt.
    while (end < text.len and wordByte(text[end])) end += 1;
    return switch (mode) {
        .insert => unreachable,
        .replace => end,
        .replace_subsequence => if (isSubsequence(text[start..end], insert)) end else caret,
        .replace_suffix => if (std.mem.endsWith(u8, insert, text[caret..end])) end else caret,
    };
}

fn isSubsequence(needle: []const u8, haystack: []const u8) bool {
    var pattern = std.unicode.Utf8View.initUnchecked(needle).iterator();
    var text = (std.unicode.Utf8View.init(haystack) catch return false).iterator();
    while (pattern.nextCodepoint()) |cp| {
        while (text.nextCodepoint()) |candidate| {
            if (candidate == cp) break;
        } else return false;
    }
    return true;
}

fn position(text: []const u8, offset: usize) Language.Position {
    const prefix = text[0..@min(offset, text.len)];
    const line_start = if (std.mem.lastIndexOfScalar(u8, prefix, '\n')) |i| i + 1 else 0;
    return .{
        .line = @intCast(std.mem.count(u8, prefix, "\n")),
        .character = @intCast(std.unicode.calcUtf16LeLen(prefix[line_start..]) catch 0),
    };
}

fn caretRect(c: *ui.Context, field: ui.TextFieldResponse) ?ui.Rect {
    const base = c.rectOf(field.id) orelse return null;
    const caret = c.ime_caret orelse return base;
    if (caret.owner != field.id) return base;
    const local = caret.rect;
    return .{ .x = base.x + local.x, .y = base.y + local.y, .w = @max(2, local.w), .h = local.h };
}

test "local completion respects word mode and minimum length" {
    var items: [4]ui.CompletionItem = undefined;
    try std.testing.expectEqual(@as(usize, 2), localWords("alpha alphabet beta", "alp", &items, 0));
    try std.testing.expectEqualStrings("alphabet", items[1].label);
    try std.testing.expectEqual(@as(usize, 0), localWords("alpha", "alpha", &items, 0));
}

test "LSP insertion modes operate on whole UTF-8 characters" {
    const t = std.testing;
    const text = "前缀𐐀 后续";
    const caret = "前".len;
    const end = "前缀𐐀".len;
    try t.expectEqual(caret, completionEnd(text, 0, caret, "前缀𐐀", .insert));
    try t.expectEqual(end, completionEnd(text, 0, caret, "前缀𐐀", .replace_suffix));
    try t.expectEqual(caret, completionEnd(text, 0, caret, "前缀𐐀x", .replace_suffix));
    try t.expectEqual(end, completionEnd(text, 0, caret, "prefix", .replace));
    try t.expectEqual(end, completionEnd(text, 0, caret, "前x缀y𐐀z", .replace_subsequence));
    try t.expectEqual(caret, completionEnd(text, 0, caret, "前缀𐐁", .replace_subsequence));
}

test "LSP completion gate and timeout leave local suggestions available" {
    const t = std.testing;
    const Scene = struct {
        buffer: ui.EditBuffer,
        completion: State = .{},
        lsp: Language = .{ .status = .ready },
        prefs: E.Settings = .{},

        fn render(scene: *@This(), c: *ui.Context) void {
            const field = ui.textField(c, "Editor", &scene.buffer, .{ .rows = 2 });
            draw(&scene.completion, c, .en, field, &scene.buffer, &scene.prefs, "Zig", &scene.lsp, true);
        }
    };
    var scene: Scene = .{ .buffer = .init(t.allocator) };
    defer scene.buffer.deinit();
    try scene.buffer.setText("printLocal pri界");
    scene.prefs.global[@backingInt(E.Id.completions_words)] = .{ .choice = @backingInt(E.WordsCompletion.fallback) };
    scene.prefs.global[@backingInt(E.Id.completions_words_min_length)] = .{ .number = 3 };
    scene.prefs.global[@backingInt(E.Id.completions_lsp)] = .{ .flag = false };
    var tester = try ui.Tester.init(t.allocator, .{});
    defer tester.deinit();
    const view = ui.View.init(&scene, Scene.render);
    tester.frame(view);
    try tester.click("Editor");
    tester.key(.end, .{});
    tester.key(.left, .{});
    tester.key(.space, .{ .ctrl = true });
    try t.expect(scene.lsp.assist_request == null);
    try t.expect(tester.has("printLocal"));

    scene.prefs.global[@backingInt(E.Id.completions_lsp)] = null;
    scene.prefs.global[@backingInt(E.Id.completions_lsp_fetch_timeout_ms)] = .{ .number = 20 };
    tester.key(.space, .{ .ctrl = true });
    const request = scene.lsp.assist_request orelse return error.ExpectedCompletionRequest;
    scene.lsp.assist_request = null;
    try t.expectEqual(@as(?u32, 20), tester.ctx.frame_after_ms);
    tester.ctx.time_ms += 20;
    tester.frame(view);
    try t.expect(scene.completion.request == null);
    const items: []const Language.Completion = &.{.{ .label = "printServer", .insert = "printServer界" }};
    scene.lsp.assist_result = .{ .request = request, .items = items };
    tester.frame(view);
    try t.expect(tester.has("printLocal") and !tester.has("printServer"));

    scene.prefs.global[@backingInt(E.Id.completions_lsp_fetch_timeout_ms)] = null;
    tester.key(.space, .{ .ctrl = true });
    const pending = scene.lsp.assist_request orelse return error.ExpectedCompletionRequest;
    scene.lsp.assist_request = null;
    tester.ctx.time_ms += 100;
    scene.lsp.assist_result = .{ .request = pending, .items = items };
    tester.frame(view);
    try t.expect(tester.has("printServer") and !tester.has("printLocal"));
    tester.key(.enter, .{});
    try t.expectEqualStrings("printLocal printServer界", scene.buffer.text());
}
