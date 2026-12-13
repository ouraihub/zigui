//! Search and position navigation through the current source document.
const std = @import("std");
const ui = @import("zigui_ui");
const Locale = @import("autocode_i18n").Locale;
const Workspace = @import("../workspace/workspace.zig").Workspace;
const editor = @import("autocode_settings_contract").editor;
const matcher = @import("autocode_syntax").search;
const max_query = @import("autocode_project_contract").max_search_query;

const Mode = enum { find, line };
const Step = enum { first, next, previous };
const Match = struct { line: usize, start: usize, end: usize };
const Results = struct {
    count: usize = 0,
    index: usize = 0,
    hit: ?Match = null,
    column: usize = 0,
};

pub const Panel = struct {
    open: bool = false,
    mode: Mode = .find,
    focus_input: bool = true,
    buffer: ?ui.EditBuffer = null,
    snapshot: ?Workspace.Snapshot = null,
    results: Results = .{},
    invalid: bool = false,
    options: matcher.Options = .{},
    search_error: ?matcher.Error = null,

    pub fn openFor(self: *Panel, mode: Mode) void {
        if (!self.open or mode != self.mode) {
            self.deinit();
            self.* = .{ .open = true, .mode = mode };
        }
    }

    pub fn deinit(self: *Panel) void {
        if (self.buffer) |*value| value.deinit();
        self.buffer = null;
    }

    pub fn draw(self: *Panel, c: *ui.Context, locale: Locale, space: *Workspace) void {
        const snapshot = space.documentSnapshot();
        if (snapshot == null) self.open = false;
        const m = c.theme.controls;
        const text_h = c.text.lineHeight(.{ .size = c.theme.font_size });
        const dialog = ui.dialog(c, "document-navigation", &self.open, .{
            .w = 420,
            .h = 4 * text_h + 2 * m.button_pad_y + 8 * m.gap,
        }) orelse {
            self.deinit();
            return;
        };
        defer dialog.end();
        const finding = self.mode == .find;
        const title = if (finding) local(locale, "Find in File", "在文件中查找") else local(locale, "Go to Line/Column", "转到行/列");
        dialog.setName(title);
        ui.text(c, title, .{ .weight = .semibold });
        const first = self.buffer == null;
        if (first) {
            self.buffer = .init(c.gpa);
            if (finding) seedQuery(&self.buffer.?, space);
        }
        const value = &self.buffer.?;
        const label = if (finding) local(locale, "Find text", "查找文本") else local(locale, "Line[:Column], starting at 1", "行[:列]，从 1 开始");
        const field = ui.textField(c, label, value, .{ .key = "document-navigation-input", .placeholder = label, .report_navigation = true });
        if (self.focus_input or c.focus == 0) {
            c.setFocus(c.preferredFocusWithin(dialog.panel.id()) orelse 0);
            self.focus_input = false;
        }

        const changed_document = !std.meta.eql(self.snapshot, snapshot);
        self.snapshot = snapshot;
        const input = value.text();
        var step: ?Step = null;
        var submit = field.submitted;
        {
            const actions = ui.div(c).row().wFull().itemsCenter().gap(m.gap);
            defer actions.end();
            if (finding) {
                const prev = ui.button(c, local(locale, "Previous", "上一个"), .{ .key = "previous" });
                const next = ui.button(c, local(locale, "Next", "下一个"), .{ .key = "next" });
                const backward = c.input.preedit == null and c.input.ime_commit == null and c.input.keyPressed(.enter, .{ .shift = true });
                if (prev.clicked or field.navigation == .up or backward) {
                    step = .previous;
                } else if (next.clicked or field.navigation == .down or field.submitted) {
                    step = .next;
                }
            } else if (ui.button(c, local(locale, "Go", "转到"), .{ .key = "go" }).clicked) {
                submit = true;
            }
            if (ui.button(c, local(locale, "Close", "关闭"), .{ .key = "close", .variant = .ghost }).clicked) {
                dialog.dismiss();
                return;
            }
        }
        if (finding) {
            const options = matchOptions(&space.editor_settings);
            if (first or changed_document or field.changed or !std.meta.eql(options, self.options)) step = .first;
            self.options = options;
            if (step) |direction| {
                const previous = self.results;
                self.search_error = null;
                self.results = search(space.documentLines().?, input, previous, direction, options, space.editor_settings.flag(.search_wrap, null)) catch |err| blk: {
                    self.search_error = err;
                    break :blk .{};
                };
                if (self.results.hit) |hit| {
                    if (direction == .first or !std.meta.eql(previous.hit, self.results.hit)) {
                        space.markSourceWithCenter(hit.line, hit.start, hit.end, space.editor_settings.flag(.search_center_on_match, null));
                        c.changed = true;
                    }
                } else if (previous.hit != null and !changed_document) {
                    space.navigation = null;
                    c.changed = true;
                }
            }
            const quiet: ui.TextOptions = .{ .color = c.theme.muted, .truncate = true };
            if (self.search_error) |err| {
                ui.text(c, switch (err) {
                    error.InvalidRegex => local(locale, "Invalid regular expression", "正则表达式无效"),
                    error.TooLarge => locale.text(.project_search_long),
                    else => local(locale, "Could not complete search", "未能完成搜索"),
                }, quiet);
            } else if (input.len == 0) {
                ui.text(c, label, quiet);
            } else if (self.results.hit) |hit| {
                const args = .{
                    self.results.index + 1,
                    self.results.count,
                    hit.line + 1,
                    self.results.column + 1,
                };
                if (locale == .zh_cn) {
                    ui.textf(c, quiet, "第 {d}/{d} 个匹配 · 第 {d} 行，第 {d} 列", args);
                } else ui.textf(c, quiet, "Match {d} of {d} · Line {d}, column {d}", args);
            } else ui.text(c, local(locale, "No matches", "没有匹配项"), quiet);
        } else {
            if (field.changed or changed_document) self.invalid = false;
            if (submit) {
                if (parsePosition(input)) |position| {
                    space.jumpTo(position.line, position.column);
                    dialog.dismiss();
                    return;
                }
                self.invalid = true;
            }
            ui.text(c, if (self.invalid) local(locale, "Enter a positive line and optional column (e.g. 12:3)", "请输入正整数行号和可选列号（如 12:3）") else label, .{ .color = c.theme.muted, .truncate = true });
        }
    }
};

fn local(locale: Locale, en: []const u8, zh: []const u8) []const u8 {
    return if (locale == .zh_cn) zh else en;
}

pub fn matchOptions(prefs: *const editor.Settings) matcher.Options {
    return .{
        .whole_word = prefs.flag(.search_whole_word, null),
        .case_sensitive = prefs.flag(.search_case_sensitive, null),
        .regex = prefs.flag(.search_regex, null),
        .smartcase = prefs.flag(.use_smartcase_search, null),
    };
}

/// Copies the last source selection/caret seed into a fresh query, not into an active search.
pub fn seedQuery(buffer: *ui.EditBuffer, space: *const Workspace) void {
    if (space.masked) return;
    const seed = &space.search_seed;
    if (seed.len == 0) return;
    switch (space.editor_settings.choice(editor.search_files.Seed, .seed_search_query_from_cursor, null)) {
        .never => return,
        .selection => if (!seed.selected) return,
        .always => {},
    }
    var escaped: [2 * max_query]u8 = undefined;
    const text = if (space.editor_settings.flag(.search_regex, null)) matcher.escapeLiteral(&escaped, seed.text()) else seed.text();
    if (text.len > max_query) return;
    buffer.setText(text) catch return;
}

fn search(document: Workspace.DocumentLines, needle: []const u8, previous: Results, step: Step, options: matcher.Options, wrap: bool) matcher.Error!Results {
    if (needle.len == 0) return .{};
    // The count is stable when stepping within the same query and snapshot.
    const index = if (previous.count == 0) 0 else switch (step) {
        .first => 0,
        .next => if (previous.index + 1 < previous.count) previous.index + 1 else if (wrap) 0 else return previous,
        .previous => if (previous.index > 0) previous.index - 1 else if (wrap) previous.count - 1 else return previous,
    };
    const compiled = try matcher.Matcher.init(needle, options, null);
    defer compiled.deinit();
    var result: Results = .{ .index = index };
    var rows = document;
    var budget: usize = 2_000_000;
    var line_index: usize = 0;
    while (rows.next()) |line| : (line_index += 1) {
        var offset: usize = 0;
        while (try compiled.findBounded(line, offset, &budget)) |match| {
            if (result.count == index) {
                result.hit = .{ .line = line_index, .start = match.start, .end = match.end };
                result.column = std.unicode.utf8CountCodepoints(line[0..match.start]) catch unreachable;
                if (step != .first and previous.count != 0) {
                    result.count = previous.count;
                    return result;
                }
            }
            result.count += 1;
            offset = matcher.nextOffset(line, match);
        }
    }
    return result;
}

/// A zero-based source position in logical lines and Unicode scalar columns.
pub const Position = struct { line: usize, column: usize, center: bool = false };

/// Parses positive, one-based `line[:column]` input into a source position.
pub fn parsePosition(input: []const u8) ?Position {
    var parts = std.mem.splitScalar(u8, input, ':');
    const line = positive(parts.next().?) orelse return null;
    const column = if (parts.next()) |part| positive(part) orelse return null else 1;
    if (parts.next() != null) return null;
    return .{ .line = line - 1, .column = column - 1 };
}

fn positive(input: []const u8) ?usize {
    const text = std.mem.trim(u8, input, " \t");
    for (text) |ch| if (!std.ascii.isDigit(ch)) return null;
    const value = std.fmt.parseInt(usize, text, 10) catch return null;
    return if (value > 0) value else null;
}

test "document search wraps in both directions when enabled and counts Unicode regex matches" {
    const t = std.testing;
    const lines: Workspace.DocumentLines = .{ .preview = &.{ "😀a.bb.", "A. aaa." } };
    const options: matcher.Options = .{ .regex = true, .case_sensitive = true };
    const input = "[ab]+\\.";
    const first = try search(lines, input, .{}, .first, options, true);
    try t.expectEqual(@as(usize, 3), first.count);
    try t.expectEqual(Match{ .line = 0, .start = 4, .end = 6 }, first.hit.?);
    try t.expectEqual(@as(usize, 1), first.column);
    const last = try search(lines, input, first, .previous, options, true);
    try t.expectEqual(Match{ .line = 1, .start = 3, .end = 7 }, last.hit.?);
    try t.expectEqual(first, try search(lines, input, last, .next, options, true));
    try t.expectEqual(first, try search(lines, input, first, .previous, options, false));
    try t.expectEqual(last, try search(lines, input, last, .next, options, false));
    try t.expect((try search(lines, "", first, .first, options, true)).hit == null);
    try t.expectError(error.InvalidRegex, search(lines, "[", .{}, .first, options, true));
}

test "search seeds obey selection and regex preferences and own their query text" {
    const t = std.testing;
    var space: Workspace = .{};
    var query = ui.EditBuffer.init(t.allocator);
    defer query.deinit();
    @memcpy(space.search_seed.bytes[0..4], "é.*");
    space.search_seed.len = 4;
    const setting = @backingInt(editor.Id.seed_search_query_from_cursor);
    space.editor_settings.global[setting] = .{ .choice = @backingInt(editor.search_files.Seed.selection) };
    seedQuery(&query, &space);
    try t.expectEqualStrings("", query.text());
    space.search_seed.selected = true;
    space.editor_settings.global[@backingInt(editor.Id.search_regex)] = .{ .flag = true };
    seedQuery(&query, &space);
    space.search_seed.bytes[0] = 'x';
    try t.expectEqualStrings("é\\.\\*", query.text());
    try query.setText("");
    space.editor_settings.global[setting] = .{ .choice = @backingInt(editor.search_files.Seed.never) };
    seedQuery(&query, &space);
    try t.expectEqualStrings("", query.text());
}

test "line and column input requires positive decimal positions" {
    try std.testing.expectEqual(Position{ .line = 11, .column = 2 }, parsePosition("12: 3").?);
    try std.testing.expectEqual(Position{ .line = 2, .column = 0 }, parsePosition("3").?);
    for ([_][]const u8{ "", "0", "1:0", "1:", "1:2:3", "-1", "1_0", "99999999999999999999999" }) |input| {
        try std.testing.expect(parsePosition(input) == null);
    }
}

test "Markdown find reveals source, wraps, and clears results after an update" {
    const t = std.testing;
    const Model = struct {
        panel: Panel = .{},
        space: Workspace = .{
            .status = .ready,
            .selection = "notes.md",
            .preview = .{ .lines = &.{ "😀match", "second match" } },
        },

        fn draw(model: *@This(), c: *ui.Context) void {
            model.space.document(c, .en, 240);
            model.panel.draw(c, .en, &model.space);
        }
    };
    var model: Model = .{};
    defer model.panel.deinit();
    var markdown = @import("zigui_markdown").Document.init(t.allocator);
    defer markdown.deinit();
    try markdown.replace("😀match\nsecond match");
    model.space.markdown_doc = &markdown;
    defer model.space.deinit(t.allocator);
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 640, .h = 440 } });
    defer tester.deinit();
    model.panel.openFor(.find);
    const view = ui.View.init(&model, Model.draw);
    tester.frame(view);
    tester.typeText("match");
    try tester.expectText("Match 1 of 2 · Line 1, column 2");
    tester.key(.enter, .{ .shift = true });
    try tester.expectText("Match 2 of 2 · Line 2, column 8");
    tester.key(.enter, .{});
    try tester.expectText("Match 1 of 2 · Line 1, column 2");
    try t.expect(model.space.show_source);
    try tester.expectText("😀match");

    model.space.clearNavigation();
    model.space.markdown_doc = null;
    model.space.preview = .{ .lines = &.{"new content"} };
    tester.frame(view);
    try tester.expectText("No matches");
    try t.expect(model.space.navigation == null);

    model.space.clearNavigation();
    model.space.preview = .{ .lines = &.{ "first line", "é😀tail" } };
    model.panel.openFor(.line);
    tester.frame(view);
    tester.typeText("2:3");
    tester.key(.enter, .{});
    try t.expect(!model.panel.open);
    const target = model.space.navigation.?;
    try t.expectEqual(@as(usize, 1), target.line);
    try t.expectEqual(@as(usize, 6), target.start);
}

test "live Markdown navigation uses unsaved text without taking focus from Find" {
    const t = std.testing;
    const Model = struct {
        panel: Panel = .{},
        space: Workspace = .{
            .status = .ready,
            .selection = "notes.md",
            .preview = .{ .lines = &.{"disk text"} },
        },

        fn draw(model: *@This(), c: *ui.Context) void {
            model.space.document(c, .en, 220);
            model.panel.draw(c, .en, &model.space);
        }
    };
    var edit = ui.EditBuffer.init(t.allocator);
    defer edit.deinit();
    const filler: [30][10]u8 = @splat("other row\n".*);
    const flat: [300]u8 = @bitCast(filler);
    try edit.setText("😀draft\r\n" ++ flat ++ "ésecond draft\n");
    var markdown = @import("zigui_markdown").Document.init(t.allocator);
    defer markdown.deinit();
    try markdown.replace("disk text");
    var model: Model = .{};
    defer model.panel.deinit();
    defer model.space.deinit(t.allocator);
    model.space.edit = &edit;
    model.space.markdown_doc = &markdown;

    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 640, .h = 440 } });
    defer tester.deinit();
    const view = ui.View.init(&model, Model.draw);
    tester.frame(view);
    try t.expect(!tester.has("Document editor"));
    try t.expect(!tester.has("Edit"));
    try tester.click("Source");
    try t.expect(tester.has("Document editor"));
    try t.expect(!tester.has("Back to preview"));
    try tester.click("Preview");
    try t.expect(!tester.has("Document editor"));

    model.panel.openFor(.find);
    tester.frame(view);
    tester.typeText("draft");
    try tester.expectText("Match 1 of 2 · Line 1, column 2");
    const input = try tester.node("Find text");
    try t.expectEqual(input.id, tester.ctx.focus);
    try t.expectEqual(ui.EditRange{ .start = 4, .end = 9 }, model.space.navigation.?.editor_range.?);
    tester.key(.enter, .{});
    try tester.expectText("Match 2 of 2 · Line 32, column 9");
    try t.expectEqual(input.id, tester.ctx.focus);
    try t.expect(!model.space.navigation.?.reveal);
    try t.expect(model.space.show_source);
    var revealed = false;
    for (tester.ctx.nodes.items) |node| if (node.content == .canvas) {
        for (node.content.canvas.shapes.items) |shape| if (shape == .text and std.mem.eql(u8, shape.text.str, "ésecond draft")) {
            revealed = true;
        };
    };
    try t.expect(revealed);

    try edit.setText("other\né😀tail\n");
    tester.frame(view);
    try tester.expectText("No matches");
    try t.expect(model.space.navigation == null);
    tester.key(.escape, .{});
    model.panel.openFor(.line);
    tester.frame(view);
    tester.typeText("2:3");
    tester.key(.enter, .{});
    try t.expect(!model.panel.open);
    try t.expectEqual(ui.EditRange{ .start = 12, .end = 12 }, model.space.navigation.?.editor_range.?);
    try t.expectEqual((try tester.node("Document editor")).id, tester.ctx.focus);
    tester.typeText("!");
    try t.expectEqualStrings("other\né😀!tail\n", edit.text());

    model.space.edit_dirty = true;
    tester.frame(view);
    try tester.click("Save");
    try t.expectEqual(Workspace.EditAction.save, model.space.edit_action.?);
    try tester.click("Compare with disk");
    try t.expect(!tester.has("Document editor"));
    try tester.click("Back to editor");
    try t.expect(tester.has("Document editor"));
    try tester.click("Discard changes…");
    try t.expect(model.space.confirm_discard);
    try tester.click("Confirm discard changes");
    try t.expectEqual(Workspace.EditAction.discard, model.space.edit_action.?);
}
