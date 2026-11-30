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
    if (caret > text.len) return;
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
    }
    if (!self.active or self.active_revision != field.revision or self.active_caret != caret) {
        self.reset();
        return;
    }
    if (requested and lsp.status == .ready and lsp.assist_request == null) {
        const request = Language.AssistRequest{
            .kind = .completion,
            .position = position(text, caret),
            .revision = field.revision,
            .token = c.frame_no,
        };
        lsp.assist_request = request;
        self.request = request;
    }
    if (self.request) |request| if (request.revision != field.revision or !std.meta.eql(request.position, position(text, caret))) {
        self.request = null;
    };

    var items: [max_items]ui.CompletionItem = undefined;
    var count: usize = 0;
    const words_mode = prefs.choice(E.WordsCompletion, .completions_words, lang);
    const server_items = hasLspItems(lsp, self.request);
    if (server_items) {
        const result = lsp.assist_result.?;
        for (result.items[0..@min(result.items.len, items.len)], 0..) |item, i| {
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
    }
    if (query.len != 0 and (std.unicode.utf8CountCodepoints(query) catch 0) >= minLength(prefs, lang) and
        (words_mode == .enabled or (words_mode == .fallback and !server_items))) count = localWords(text, query, &items, count);
    // Local labels borrow the edit buffer; accepting a suggestion can reallocate it this frame.
    const first_local = if (server_items) @min(lsp.assist_result.?.items.len, items.len) else 0;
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
    const range: ui.EditRange = .{ .start = caret -| query.len, .end = caret };
    ui.replaceCompletion(c, field, buffer, range, insert) catch return;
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

fn hasLspItems(lsp: *const Language, request: ?Language.AssistRequest) bool {
    const r = request orelse return false;
    const result = lsp.assist_result orelse return false;
    return std.meta.eql(result.request, r) and result.items.len != 0;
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
