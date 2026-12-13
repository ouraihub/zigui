const std = @import("std");
const ui = @import("zigui_ui");
const Workspace = @import("../workspace/workspace.zig").Workspace;
const project_data = @import("autocode_project_contract");
const E = @import("autocode_settings_contract").editor;
const P = E.panels;
const draw = @import("outline_panel.zig").draw;
const Language = @import("autocode_language_contract").State;
const document = @import("../editor/editor_document_lsp.zig");
const drawDocument = @import("outline_panel.zig").drawDocument;

test "outline groups validated excerpts and applies file and folder settings" {
    const t = std.testing;
    const Model = struct {
        space: Workspace,
        git: project_data.GitPanelResult,

        fn frame(self: *@This(), c: *ui.Context) void {
            _ = draw(c, .en, &self.space, 450, &self.git, "", false);
        }
    };
    var model: Model = .{
        .space = .{ .status = .ready, .definition_results = .{
            .arena = .init(t.allocator),
            .mode = .multi_buffer,
            .generation = 1,
            .references = true,
            .rows = &.{
                .{ .path = "src/deep/b.zig", .point = .{ .line = 2 }, .hash = @splat(0), .draft = false, .first_line = 2, .lines = &.{"second hit"} },
                .{ .path = "src/deep/a.zig", .point = .{}, .hash = @splat(0), .draft = false, .lines = &.{"first hit"} },
                .{ .path = "src/deep/b.zig", .point = .{ .line = 4 }, .hash = @splat(0), .draft = false, .first_line = 4, .lines = &.{"third hit"} },
            },
        } },
        .git = .{ .ready = .{ .arena = .init(t.allocator), .changes = &.{
            .{ .path = "src/deep/b.zig", .worktree = .untracked },
            .{ .path = "elsewhere.zig", .worktree = .deleted },
        } } },
    };
    defer model.space.deinit(t.allocator);
    defer model.git.deinit();
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 500, .h = 500 } });
    defer tester.deinit();
    const view = ui.View.init(&model, Model.frame);
    const prefs = &model.space.editor_settings.global;
    tester.frame(view);
    try tester.expectText("src/deep");
    try tester.expectText("?");
    try t.expect(!tester.has("D"));
    const file_x = tester.ctx.node((try tester.node("a.zig")).last_child).rect.x;
    const folder_x = (try tester.find("src/deep")).x;
    prefs[@backingInt(E.Id.outline_panel_file_icons)] = .{ .flag = false };
    prefs[@backingInt(E.Id.outline_panel_git_status)] = .{ .flag = false };
    prefs[@backingInt(E.Id.outline_panel_folder_indicator)] = .{ .choice = @backingInt(P.FolderIndicator.both) };
    tester.frame(view);
    try t.expect(tester.ctx.node((try tester.node("a.zig")).last_child).rect.x < file_x);
    try t.expect((try tester.find("src/deep")).x > folder_x);
    try t.expect(!tester.has("?"));
    prefs[@backingInt(E.Id.outline_panel_auto_fold_dirs)] = .{ .flag = false };
    prefs[@backingInt(E.Id.outline_panel_multi_buffer_hide_symbols)] = .{ .flag = true };
    tester.frame(view);
    try tester.expectText("src");
    try tester.expectText("deep");
    try tester.expectText("b.zig");
    try t.expect(!tester.has("src/deep"));
    try t.expect(!tester.has("3:1  second hit"));
    model.space.edit_private = true;
    tester.frame(view);
    try t.expect(!tester.has("b.zig"));
    model.space.edit_private = false;
    prefs[@backingInt(E.Id.outline_panel_multi_buffer_hide_symbols)] = null;
    tester.frame(view);
    try tester.click("5:1  third hit");
    try t.expectEqual(@as(?usize, 2), model.space.definition_results.?.picked);
}

test "outline jumps in the current editor and ignores stale highlight results" {
    const t = std.testing;
    const symbols = Language.documentIndex(.symbols).?;
    const highlights = Language.documentIndex(.highlights).?;
    const Model = struct {
        buffer: ui.EditBuffer,
        space: Workspace = .{ .lsp = .{ .status = .ready } },
        filter: []const u8 = "",
        selection: ?ui.EditRange = null,
        highlighted: bool = false,

        fn draw(self: *@This(), c: *ui.Context) void {
            const parent = ui.div(c);
            defer parent.end();
            self.space.edit = &self.buffer;
            self.space.outline_field_id = parent.id();
            if (document.outline(c, parent.id(), self.buffer.revision, &self.space.editor_settings, null, &self.space.lsp)) |source|
                _ = drawDocument(c, .en, &self.space, 70, null, self.filter, self.filter.len != 0, source);
            var opts: ui.TextFieldOptions = .{ .rows = 3 };
            document.options(c, parent.id(), &self.buffer, &self.space.editor_settings, null, &self.space.lsp, &opts, &.{}, &.{});
            self.highlighted = opts.decorations.document_highlights != null;
            const field = ui.textField(c, "Editor", &self.buffer, opts);
            self.selection = field.selection;
            document.afterField(c, parent.id(), field, &self.buffer, &self.space.editor_settings, &self.space.lsp);
        }
    };
    var model: Model = .{ .buffer = ui.EditBuffer.init(t.allocator) };
    defer model.buffer.deinit();
    try model.buffer.setText("first\n😀body\n😀broken\nother\nlast");
    const range: Language.Range = .{ .start = .{ .line = 1, .character = 2 }, .end = .{ .line = 1, .character = 6 } };
    const root: Language.Annotation = .{ .range = .{ .start = .{}, .end = .{ .character = 5 } }, .text = "first", .symbol = .{ .parent = null, .extent = .{ .start = .{}, .end = .{ .line = 2, .character = 8 } } } };
    const child: Language.Annotation = .{ .range = range, .text = "body", .symbol = .{ .parent = 0, .extent = .{ .start = .{ .line = 1 }, .end = range.end } } };
    const invalid_range: Language.Range = .{ .start = .{ .line = 2, .character = 1 }, .end = .{ .line = 2, .character = 8 } };
    const broken: Language.Annotation = .{ .range = invalid_range, .text = "broken", .symbol = .{ .parent = 0, .extent = .{ .start = .{ .line = 2 }, .end = invalid_range.end } } };
    const orphan: Language.Annotation = .{ .range = range, .text = "orphan", .symbol = .{ .parent = 2, .extent = range } };
    const other_range: Language.Range = .{ .start = .{ .line = 3 }, .end = .{ .line = 3, .character = 5 } };
    const last_range: Language.Range = .{ .start = .{ .line = 4 }, .end = .{ .line = 4, .character = 4 } };
    const other: Language.Annotation = .{ .range = other_range, .text = "other", .symbol = .{ .parent = null, .extent = other_range } };
    const last: Language.Annotation = .{ .range = last_range, .text = "last", .symbol = .{ .parent = null, .extent = last_range } };
    const prefs = &model.space.editor_settings;
    const lsp = &model.space.lsp;
    prefs.global[@backingInt(E.Id.document_symbols)] = .{ .choice = 1 };
    prefs.global[@backingInt(E.Id.expand_outlines_with_depth)] = .{ .number = 0 };
    prefs.global[@backingInt(E.Id.outline_panel_indent_size)] = .{ .number = 32 };
    prefs.global[@backingInt(E.Id.outline_panel_auto_reveal_entries)] = .{ .flag = false };
    prefs.global[@backingInt(E.Id.lsp_highlight_debounce)] = .{ .number = 0 };
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 500, .h = 400 } });
    defer tester.deinit();
    const view = ui.View.init(&model, Model.draw);
    tester.frame(view);
    const request_sent = lsp.document_requests[symbols].?;
    var stale = request_sent;
    stale.token +%= 1;
    var stale_row = root;
    stale_row.text = "stale";
    lsp.document_results[symbols] = .{ .request = stale, .annotations = &.{stale_row} };
    tester.frame(view);
    try t.expectError(error.NotFound, tester.click("1: stale"));
    lsp.document_results[symbols] = .{ .request = request_sent, .annotations = &.{ root, child, broken, orphan, other, last } };
    tester.frame(view);
    try t.expect(!tester.has("2: body"));
    model.filter = "BDY";
    tester.frame(view);
    try tester.expectText("2: body");
    try tester.expectText("1: first");
    try t.expect(!tester.has("4: other"));
    model.filter = "";
    tester.frame(view);
    try tester.click("Expand 1: first");
    tester.frame(view);
    try t.expect(!tester.has("3: broken"));
    try t.expect(!tester.has("2: orphan"));
    const x = (try tester.find("1: first")).x;
    try t.expectApproxEqAbs(x + 32, (try tester.find("2: body")).x, 0.01);
    const guides = struct {
        fn visible(ui_test: *ui.Tester) !bool {
            const button = try ui_test.node("2: body");
            const indent = ui_test.ctx.node(ui_test.ctx.node(button.parent).first_child);
            return indent.first_child < ui_test.ctx.nodes.items.len;
        }
    }.visible;
    try t.expect(try guides(&tester));
    prefs.global[@backingInt(E.Id.outline_panel_indent_guides_show)] = .{ .choice = @backingInt(P.ShowIndentGuides.never) };
    tester.frame(view);
    try t.expect(!try guides(&tester));
    try t.expectApproxEqAbs(x + 32, (try tester.find("2: body")).x, 0.01);
    prefs.global[@backingInt(E.Id.outline_panel_indent_size)] = .{ .number = 0 };
    tester.frame(view);
    try t.expectApproxEqAbs(x, (try tester.find("2: body")).x, 0.01);
    try tester.click("2: body");
    try t.expectEqual(@as(?u32, 1), tester.ctx.frame_after_ms);
    tester.frame(view);
    try t.expectEqual(@as(usize, 10), model.selection.?.end);
    const query = lsp.document_requests[highlights].?;
    try t.expectEqualDeep(range.start, query.position);
    lsp.document_results[highlights] = .{ .request = query, .annotations = &.{.{ .range = range }} };
    tester.frame(view);
    try t.expect(model.highlighted);
    try tester.click("Collapse 1: first");
    tester.frame(view);
    try t.expect(!tester.has("2: body"));
    prefs.global[@backingInt(E.Id.outline_panel_auto_reveal_entries)] = .{ .flag = true };
    tester.frame(view);
    try t.expect((try tester.node("2: body")).semantic.button.selected.?);
    try tester.click("Editor");
    tester.key(.end, .{ .ctrl = true });
    // Move inside the final symbol; its exclusive end is not active.
    tester.key(.left, .{});
    tester.frame(view);
    try t.expect((try tester.node("5: last")).semantic.button.selected.?);
    const list_rect = try tester.find("document-symbols");
    try t.expect(list_rect.contains((try tester.find("5: last")).center()));
    lsp.document_results[highlights] = .{ .request = lsp.document_requests[highlights].?, .annotations = &.{.{ .range = last_range }} };
    tester.frame(view);
    try t.expect(model.highlighted);
    try model.buffer.setText("changed");
    tester.frame(view);
    try t.expect(!model.highlighted);
    try t.expect(!tester.has("1: first"));
}

test "outline dock focuses the filter and keeps only the pinned document across tab changes" {
    const t = std.testing;
    const Shell = @import("../root.zig").Shell;
    var shell: Shell = .{ .locale = .en, .active_tab = .overview };
    defer shell.deinit(t.allocator);
    var buffer = ui.EditBuffer.init(t.allocator);
    defer buffer.deinit();
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 950, .h = 650 } });
    defer tester.deinit();
    const view = ui.View.init(&shell, Shell.view);
    tester.frame(view);
    try tester.click("Outline Panel");
    const filter = "Search buffer symbols…";
    try t.expectEqual((try tester.node(filter)).id, tester.ctx.focus);
    const pane = for (tester.ctx.nodes.items) |node| {
        if (node.semantic == .group and std.mem.eql(u8, node.name orelse "", "Outline Panel")) break node.rect;
    } else return error.MissingOutlinePanel;
    const empty = try tester.find("No outlines available");
    try t.expect(empty.y > pane.y + pane.h / 3);
    try tester.expectText("Toggle panel:  Ctrl-B");
    tester.ctx.input.pushKey(.{ .key = .character, .character = 'b', .mods = .{ .ctrl = true } });
    tester.frame(view);
    try t.expect(!tester.has(filter));
    try tester.click("Outline Panel");

    try buffer.setText("first\nsecond");
    shell.workspace.status = .ready;
    shell.workspace.selection = "first.zig";
    shell.workspace.preview = .{ .lines = &.{ "first", "second" } };
    shell.workspace.edit = &buffer;
    shell.workspace.edit_enabled = true;
    shell.workspace.lsp.status = .ready;
    shell.workspace.editor_settings.global[@backingInt(E.Id.document_symbols)] = .{ .choice = 1 };
    shell.revealWorkspace();
    tester.frame(view);
    const slot = Language.documentIndex(.symbols).?;
    const first: Language.Range = .{ .start = .{}, .end = .{ .character = 5 } };
    const second: Language.Range = .{ .start = .{ .line = 1 }, .end = .{ .line = 1, .character = 6 } };
    shell.workspace.lsp.document_results[slot] = .{ .request = shell.workspace.lsp.document_requests[slot].?, .annotations = &.{
        .{ .range = first, .text = "first", .symbol = .{ .parent = null, .extent = first } },
        .{ .range = second, .text = "second", .symbol = .{ .parent = null, .extent = second } },
    } };
    tester.frame(view);
    try tester.click("Pin Active Outline");
    shell.workspace.clearNavigation();
    shell.workspace.selection = "another.zig";
    shell.workspace.lsp.document_results[slot] = null;
    shell.active_tab = .overview;
    tester.frame(view);
    try tester.click(filter);
    tester.typeText("SCND");
    try t.expect(!tester.has("1: first"));
    try tester.click("2: second");
    try t.expectEqualDeep(second.start, shell.outline.picked.?);
    try tester.click("Unpin Outline");
    try t.expect(shell.outline.picked == null and !tester.has("2: second"));
    try tester.expectText("No matches for query");
    try tester.click("Clear outline filter");
    try tester.expectText("No outlines available");
}
