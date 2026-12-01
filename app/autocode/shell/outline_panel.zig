//! Read-only navigation for the live editor or its validated LSP excerpt results.
const std = @import("std");
const ui = @import("zigui_ui");
const Locale = @import("autocode_i18n").Locale;
const Workspace = @import("workspace.zig").Workspace;
const project_data = @import("autocode_project_contract");
const Results = @import("definition_results.zig").Results;
const samePath = @import("document_tabs.zig").samePath;
const document = @import("editor_document_lsp.zig");
const Language = @import("autocode_language_contract").State;
const E = @import("autocode_settings_contract").editor;
const P = E.panels;
const tr = @import("settings_content.zig").localized;

pub fn draw(c: *ui.Context, locale: Locale, space: *Workspace, height: f32, git: ?*const project_data.GitPanelResult) void {
    if (height <= 0) return;
    if (space.status != .absent and !space.masked and !space.edit_read_only and !space.edit_private) {
        if (space.definition_results) |*results| if (results.multiBufferActive()) {
            drawResults(c, space, results, height, git);
            return;
        };
        if (space.outline_field_id) |field| {
            if (space.edit) |buffer| {
                if (drawOutline(c, locale, space, field, buffer, height, git)) return;
            }
        }
    }
    ui.text(c, tr(locale, "No document symbols available", "没有可用的文档符号"), .{ .color = c.theme.muted, .wrap = true });
}

const OutlineState = struct {
    token: ?u64 = null,
    depth: usize = 0,
    toggled: std.StaticBitSet(Language.max_document_symbols) = .empty,
    revealed: ?usize = null,

    fn closed(state: *const OutlineState, index: usize, depth: usize) bool {
        return (depth >= state.depth) != state.toggled.isSet(index);
    }
};

const Row = struct {
    jump: usize,
    depth: usize = 0,
    has_children: bool = false,
};

const PathRow = struct {
    path: []const u8,
    skip: usize,
    depth: usize,
    children: usize = 0,
    kind: enum { folder, file, excerpt },
    index: usize = 0,
};

const Style = struct {
    row_h: f32,
    step: f32,
    guides: bool,
    file_icons: bool,
    folder_indicator: P.FolderIndicator,
    git: bool,

    fn read(c: *const ui.Context, prefs: *const E.Settings) Style {
        const m = c.theme.controls;
        return .{
            .row_h = @max(1.4 * c.theme.font_size, m.icon_size + 2 * m.inset),
            .step = prefs.number(.outline_panel_indent_size, null),
            .guides = prefs.choice(P.ShowIndentGuides, .outline_panel_indent_guides_show, null) == .always,
            .file_icons = prefs.flag(.outline_panel_file_icons, null),
            .folder_indicator = prefs.choice(P.FolderIndicator, .outline_panel_folder_indicator, null),
            .git = prefs.flag(.outline_panel_git_status, null) and prefs.flag(.git_enable_status, null) and !prefs.flag(.git_disable_git, null),
        };
    }

    fn indent(style: Style, c: *ui.Context, depth: usize) void {
        if (depth == 0 or style.step <= 0) return;
        const box = ui.div(c).w(@as(f32, @floatFromInt(depth)) * style.step).hFull().shrink(1).clip();
        defer box.end();
        if (style.guides) for (0..depth) |level| {
            c.keyInt(level);
            ui.div(c).absolute((@as(f32, @floatFromInt(level)) + 0.5) * style.step, 0)
                .size(c.theme.controls.stroke, style.row_h).bg(c.theme.border).end();
        };
    }
};

const PathTree = struct {
    rows: std.ArrayList(PathRow) = .empty,
    parents: std.ArrayList(usize) = .empty,
    previous: []const u8 = "",

    // Input is component-ordered: all files under a directory are consecutive.
    fn file(tree: *PathTree, a: std.mem.Allocator, path: []const u8, index: usize) void {
        var parts = std.mem.splitScalar(u8, path, '/');
        var start: usize = 0;
        var depth: usize = 0;
        while (parts.next()) |part| {
            const end = start + part.len;
            if (end == path.len) {
                tree.append(a, .{ .path = path, .skip = start, .depth = depth, .kind = .file, .index = index });
                break;
            }
            const prefix = path[0..end];
            if (depth >= tree.parents.items.len or end >= tree.previous.len or tree.previous[end] != '/' or
                !samePath(prefix, tree.previous[0..end]))
            {
                tree.parents.shrinkRetainingCapacity(depth);
                tree.append(a, .{ .path = prefix, .skip = start, .depth = depth, .kind = .folder });
                tree.parents.append(a, tree.rows.items.len - 1) catch oom();
            }
            start = end + 1;
            depth += 1;
        }
        tree.parents.shrinkRetainingCapacity(depth);
        tree.previous = path;
    }

    fn append(tree: *PathTree, a: std.mem.Allocator, item: PathRow) void {
        if (item.depth != 0) tree.rows.items[tree.parents.items[item.depth - 1]].children += 1;
        tree.rows.append(a, item) catch oom();
    }

    fn finish(tree: *PathTree, compact: bool) []const PathRow {
        const all = tree.rows.items;
        if (!compact) return all;
        var count: usize = 0;
        var i: usize = 0;
        var removed: usize = 0;
        // Discard folded indentation once we leave a compacted branch.
        const folded = tree.parents.items.ptr[0..tree.parents.capacity];
        while (i < all.len) : (i += 1) {
            var row = all[i];
            while (removed != 0 and row.depth <= folded[removed - 1]) removed -= 1;
            row.depth -= removed;
            while (all[i].kind == .folder and all[i].children == 1 and all[i + 1].kind == .folder) {
                folded[removed] = all[i].depth;
                removed += 1;
                i += 1;
                row.path = all[i].path;
            }
            all[count] = row;
            count += 1;
        }
        return all[0..count];
    }
};

fn activePath(space: *const Workspace) ?[]const u8 {
    const selected = space.selection orelse return null;
    for (space.entries) |entry| if (entry.kind == .file and samePath(entry.id, selected)) return entry.id;
    return null;
}

fn statusFor(space: *const Workspace, git: ?*const project_data.GitPanelResult, path: []const u8) ?project_data.GitChange.Status {
    if (git) |result| if (result.* == .ready) {
        for (result.ready.changes) |change| if (samePath(change.path, path)) {
            if (change.staged == .conflict) return .conflict;
            return change.worktree orelse change.staged;
        };
        if (!result.ready.limited) return null;
    };
    // Line marks only describe the current file; never apply them to another excerpt.
    if (space.selection) |selected| if (samePath(selected, path)) {
        if (space.git_markers) |marks| if (marks.len != 0) return .modified;
    };
    return null;
}

fn drawPath(c: *ui.Context, space: *const Workspace, item: PathRow, style: Style, git: ?*const project_data.GitPanelResult, results: ?*Results) void {
    const m = c.theme.controls;
    const box = ui.div(c).row().wFull().h(style.row_h).shrink(0).px(m.inset).gap(m.inset).itemsCenter().clip();
    defer box.end();
    style.indent(c, item.depth);
    const label = switch (item.kind) {
        .folder, .file => c.alloc().dupe(u8, item.path[item.skip..]) catch oom(),
        .excerpt => results.?.rows[item.index].outlineLabel(c.alloc()) catch oom(),
    };
    const selected = if (results) |r| r.selected < r.rows.len and (if (item.kind == .excerpt) r.selected == item.index else
        item.kind == .file and samePath(r.rows[r.selected].path, item.path)) else item.kind == .file;
    if (results) |r| if (item.kind != .folder) {
        const interaction = box.interact(.{ .name = label, .cursor = .hand });
        c.node(box.index).semantic = .{ .button = .{ .selected = selected } };
        if (interaction.hovered) _ = box.bg(c.theme.surface_hover);
        if (c.focus == interaction.id) _ = box.border(c.theme.focus, m.stroke);
        if (interaction.clicked) r.openFromOutline(c, if (item.kind == .file and selected) r.selected else item.index);
    };
    if (selected) _ = box.bg(c.theme.tab_selected_background orelse c.theme.surface_pressed);

    if (item.kind == .folder) {
        if (style.folder_indicator != .icon) space.icons.chevron(c, true);
        if (style.folder_indicator != .chevron) space.icons.folder(c, std.Io.Dir.path.basename(item.path), true);
    } else if (item.kind == .file and style.file_icons) space.icons.file(c, label);

    const status = if (item.kind == .file and style.git) statusFor(space, git, item.path) else null;
    const text_box = ui.div(c).w(0).grow(1).clip();
    ui.text(c, label, .{ .truncate = true, .color = if (item.kind == .folder) c.theme.muted else null });
    text_box.end();
    if (status) |s| ui.text(c, switch (s) {
        .added => "A",
        .modified => "M",
        .deleted => "D",
        .untracked => "?",
        .conflict => "!",
    }, .{ .color = c.theme.accent });
}

fn locationLess(rows: []const @import("definition_results.zig").Row, left: usize, right: usize) bool {
    var a = std.mem.splitScalar(u8, rows[left].path, '/');
    var b = std.mem.splitScalar(u8, rows[right].path, '/');
    while (a.next()) |x| {
        const y = b.next() orelse return false;
        if (samePath(x, y)) continue;
        if (@import("builtin").os.tag == .windows) return std.ascii.orderIgnoreCase(x, y) == .lt;
        return std.mem.lessThan(u8, x, y);
    }
    return b.next() != null or left < right;
}

fn drawResults(c: *ui.Context, space: *const Workspace, results: *Results, height: f32, git: ?*const project_data.GitPanelResult) void {
    const a = c.alloc();
    const prefs = &space.editor_settings;
    const hide = prefs.flag(.outline_panel_multi_buffer_hide_symbols, null);
    const style = Style.read(c, prefs);
    const order = a.alloc(usize, results.rows.len) catch oom();
    for (order, 0..) |*item, i| item.* = i;
    std.mem.sortUnstable(usize, order, results.rows, locationLess);
    var tree: PathTree = .{};
    for (order) |index| {
        const path = results.rows[index].path;
        if (!samePath(path, tree.previous)) tree.file(a, path, index);
        if (!hide) tree.rows.append(a, .{
            .path = path,
            .skip = 0,
            .depth = tree.parents.items.len + 1,
            .kind = .excerpt,
            .index = index,
        }) catch oom();
    }
    const rows = tree.finish(prefs.flag(.outline_panel_auto_fold_dirs, null));
    c.keyInt(results.generation);
    const view = ui.div(c).wFull();
    defer view.end();
    const list = ui.virtualList(c, "outline-excerpts", rows.len, style.row_h, height);
    defer list.end();
    for (rows[list.first..list.stop]) |row| {
        c.keyInt(switch (row.kind) {
            .excerpt => row.index * 2 + 1,
            .file, .folder => std.hash.Wyhash.hash(@backingInt(row.kind), row.path) & ~@as(u64, 1),
        });
        drawPath(c, space, row, style, git, results);
        if (!results.open) break;
    }
}

fn drawOutline(c: *ui.Context, locale: Locale, space: *const Workspace, field: ui.Id, buffer: *const ui.EditBuffer, height: f32, git: ?*const project_data.GitPanelResult) bool {
    const prefs = &space.editor_settings;
    const source = document.outline(c, field, buffer.revision, prefs, space.language_name, &space.lsp);
    const symbols = if (source) |value| value.items else &.{};
    const a = c.alloc();
    var tree: PathTree = .{};
    if (activePath(space)) |path| tree.file(a, path, 0);
    const files = tree.finish(prefs.flag(.outline_panel_auto_fold_dirs, null));
    var storage: [Language.max_document_symbols]?Row = undefined;
    const rows = storage[0..symbols.len];
    const active = if (source) |value| project(document.Document.init(a, buffer.text()), symbols, rows, value.caret) else null;

    c.keyInt(field);
    const view = ui.div(c).wFull();
    defer view.end();
    const outline = c.useState(OutlineState, view.id());
    const depth: usize = @intFromFloat(prefs.number(.expand_outlines_with_depth, null));
    const token = if (source) |value| value.token else null;
    if (outline.token != token) outline.* = .{ .token = token, .depth = depth } else if (outline.depth != depth) {
        outline.depth = depth;
        outline.toggled = .empty;
    }
    const reveal = if (prefs.flag(.outline_panel_auto_reveal_entries, null)) active else null;
    const changed = outline.revealed != reveal;
    outline.revealed = reveal;
    if (changed) if (reveal) |index| {
        var parent = symbols[index].symbol.?.parent;
        while (parent) |i| : (parent = symbols[i].symbol.?.parent) {
            outline.toggled.setValue(i, rows[i].?.depth >= outline.depth);
        }
    };

    var visible: [Language.max_document_symbols]usize = undefined;
    var count: usize = 0;
    var closed_depth: ?usize = null;
    var reveal_row: ?usize = null;
    for (rows, 0..) |row, i| {
        const item = row orelse continue;
        if (closed_depth) |collapsed| if (item.depth > collapsed) continue;
        closed_depth = if (item.has_children and outline.closed(i, item.depth)) item.depth else null;
        if (changed and reveal == i) reveal_row = files.len + count;
        visible[count] = i;
        count += 1;
    }
    if (count == 0 and files.len == 0) return false;

    const style = Style.read(c, prefs);
    const row_h = style.row_h;
    const list = ui.virtualListReveal(c, "document-symbols", files.len + count, row_h, height, reveal_row);
    defer list.end();
    for (list.first..list.stop) |index| {
        if (index < files.len) c.keyInt(index * 2) else c.keyInt(visible[index - files.len] * 2 + 1);
        if (index < files.len) {
            drawPath(c, space, files[index], style, git, null);
            continue;
        }
        const i = visible[index - files.len];
        const item = rows[i].?;
        const row = ui.div(c).row().wFull().h(row_h).shrink(0).itemsCenter().clip();
        defer row.end();
        if (active == i) _ = row.bg(c.theme.tab_selected_background orelse c.theme.surface_pressed);
        style.indent(c, files.len + item.depth);
        const title = a.print("{d}: {s}", .{ @as(u64, symbols[i].range.start.line) + 1, symbols[i].text }) catch oom();
        if (item.has_children) {
            const closed = outline.closed(i, item.depth);
            const label = a.print("{s} {s}", .{ if (closed) tr(locale, "Expand", "展开") else tr(locale, "Collapse", "折叠"), title }) catch oom();
            const toggle_key = a.print("toggle-{d}", .{i}) catch oom();
            if (ui.iconButton(c, toggle_key, label, if (closed) .chevron_right else .chevron_down, .{ .size = row_h }).clicked)
                outline.toggled.toggle(i);
        } else ui.div(c).w(row_h).shrink(0).end();
        const symbol_key = a.print("symbol-{d}", .{i}) catch oom();
        if (ui.button(c, title, .{ .key = symbol_key, .variant = .ghost, .height = row_h, .truncate = true, .selected = active == i }).clicked)
            source.?.jumpTo(c, item.jump);
    }
    return true;
}

fn project(doc: document.Document, symbols: []const Language.Annotation, rows: []?Row, caret: ?usize) ?usize {
    var active: ?usize = null;
    var best_span: usize = 0;
    for (symbols, rows, 0..) |item, *row, i| {
        row.* = null;
        const symbol = item.symbol orelse continue;
        if (item.text.len == 0) continue;
        const select = doc.range(item.range) orelse continue;
        const extent = doc.range(symbol.extent) orelse continue;
        if (select.start < extent.start or select.end > extent.end) continue;
        const depth = if (symbol.parent) |parent| blk: {
            if (parent >= i or rows[parent] == null) continue;
            rows[parent].?.has_children = true;
            break :blk rows[parent].?.depth + 1;
        } else 0;
        row.* = .{ .jump = select.start, .depth = depth };
        if (caret) |at| {
            if (at < extent.start or (at >= extent.end and at != extent.start)) continue;
            const span = extent.end - extent.start;
            if (active == null or depth > rows[active.?].?.depth or (depth == rows[active.?].?.depth and span < best_span)) {
                active = i;
                best_span = span;
            }
        }
    }
    return active;
}

fn oom() noreturn {
    @panic("document Outline: out of memory");
}

test "outline jumps in the current editor and ignores stale highlight results" {
    const t = std.testing;
    const symbols = Language.documentIndex(.symbols).?;
    const highlights = Language.documentIndex(.highlights).?;
    const Model = struct {
        buffer: ui.EditBuffer,
        space: Workspace = .{ .lsp = .{ .status = .ready } },
        selection: ?ui.EditRange = null,
        highlighted: bool = false,

        fn draw(self: *@This(), c: *ui.Context) void {
            const parent = ui.div(c);
            defer parent.end();
            _ = drawOutline(c, .en, &self.space, parent.id(), &self.buffer, 70, null);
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

test {
    _ = @import("outline_settings_test.zig");
}
