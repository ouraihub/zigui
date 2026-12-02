//! Read-only file, command and project search pickers. I/O stays with the host.
const std = @import("std");
const ui = @import("zigui_ui");
const i18n = @import("autocode_i18n");
const project = @import("autocode_project_contract");
const Workspace = @import("workspace.zig").Workspace;
const menu = @import("app_menu.zig");
const document = @import("document_nav.zig");
const editor = @import("autocode_settings_contract").editor;

pub const Hit = project.SearchResult.Hit;
pub const Mode = enum { files, commands, project, recent };
pub const Selection = union(enum) {
    file: struct { path: []const u8, position: ?document.Position },
    recent: []const u8,
    command: menu.Command,
    hit: Hit,
};

const search_debounce_ms = 250;

pub const Picker = struct {
    mode: Mode = .files,
    open: bool = false,
    anchor: ?ui.Id = null,
    query: ?ui.EditBuffer = null,
    selected: usize = 0,
    initial_focus: bool = true,
    submit_search: bool = false,
    query_changed_at: u64 = 0,
    last_hit_click: ?usize = null,
    expanded: bool = false,
    reveal_pending: bool = true,
    picked_hit: ?Hit = null,
    search_revision: ?u64 = null,
    search: union(enum) { idle, running, failed, invalid_regex, result: project.SearchResult } = .idle,

    pub fn deinit(self: *Picker) void {
        if (self.query) |*value| value.deinit();
        self.clearSearch();
        self.* = .{};
    }

    pub fn clearSearch(self: *Picker) void {
        self.search_revision = null;
        if (self.search == .result) self.search.result.deinit();
        self.search = .idle;
        self.selected = 0;
        self.last_hit_click = null;
        self.expanded = false;
        self.reveal_pending = true;
    }

    pub fn openFor(self: *Picker, mode: Mode) void {
        self.deinit();
        self.mode = mode;
        self.open = true;
    }

    pub fn draw(
        self: *Picker,
        c: *ui.Context,
        locale: i18n.Locale,
        space: *const Workspace,
        available: menu.Commands,
        recent: []const []const u8,
    ) ?Selection {
        const title = locale.text(switch (self.mode) {
            .files => .go_to_file,
            .commands => .command_palette,
            .project => .find_project,
            .recent => .open_recent,
        });
        const anchor = self.anchor;
        const rect = if (anchor) |id| c.rectOf(id) else null;
        if (anchor != null and rect == null) {
            self.open = false;
            return null;
        }
        const height = @min(365, if (rect) |r| @max(0, c.size.h - r.y - r.h) else c.size.h);
        const dialog = if (rect) |r|
            ui.contextMenu(c, "navigation-picker", &self.open, anchor.?, .{ .x = r.x, .y = r.y + r.h }, .{ .w = 420, .h = height })
        else
            ui.dialog(c, "navigation-picker", &self.open, .{ .w = 640, .h = height });
        const popup = dialog orelse return null;
        defer popup.end();
        popup.setName(title);
        const selection = self.drawContents(c, locale, space, available, recent, height, popup.panel.id());
        if (selection != null) popup.dismiss();
        return selection;
    }

    /// Draw in a width-constrained dock body. Picks never close or reset it.
    pub fn drawDock(self: *Picker, c: *ui.Context, locale: i18n.Locale, space: *const Workspace, height: f32) ?Selection {
        std.debug.assert(self.mode == .project);
        if (height <= 0) return null;
        const body = ui.div(c).wFull().h(height).scrollY().clip();
        defer body.end();
        return self.drawContents(c, locale, space, .full, &.{}, height, null);
    }

    fn drawContents(self: *Picker, c: *ui.Context, locale: i18n.Locale, space: *const Workspace, available: menu.Commands, recent: []const []const u8, height: f32, modal_id: ?ui.Id) ?Selection {
        const first = self.query == null;
        if (first) {
            self.query = .init(c.gpa);
            if (self.mode == .project) document.seedQuery(&self.query.?, space);
            self.query_changed_at = c.time_ms;
        }
        const label = locale.text(switch (self.mode) {
            .files => .file_query,
            .commands => .command_query,
            .project => .project_query,
            .recent => .recent_query,
        });
        const field = ui.textField(c, label, &self.query.?, .{
            .key = "navigation-query",
            .placeholder = label,
            .report_navigation = true,
        });
        if (modal_id) |id| if (c.focus == 0) {
            c.setFocus(c.preferredFocusWithin(id) orelse 0);
        };
        const query = self.query.?.text();
        var filter = std.mem.trim(u8, query, " \t");
        var position: ?document.Position = null;
        if (self.mode == .files) if (std.mem.indexOfScalar(u8, filter, ':')) |colon| {
            position = document.parsePosition(filter[colon + 1 ..]);
            filter = std.mem.trimEnd(u8, filter[0..colon], " \t");
            if (position == null or filter.len == 0) {
                ui.text(c, locale.text(.invalid_file_position), .{ .wrap = true });
                return null;
            }
        };
        if (field.changed) {
            self.selected = 0;
            self.initial_focus = true;
            self.query_changed_at = c.time_ms;
        }
        const results: []const Selection = switch (self.mode) {
            .files => fileMatches(c.alloc(), space, filter, position),
            .commands => commandMatches(c, locale, available, filter),
            .project => self.projectMatches(c, locale, query, field.changed, field.submitted, space.editor_settings.flag(.search_on_type, null)),
            .recent => recentMatches(c, recent, filter),
        };
        if (self.mode == .recent and recent.len == 0) {
            ui.text(c, locale.text(.recent_empty), .{ .color = c.theme.muted });
            return null;
        }
        if (results.len == 0) {
            if (self.mode != .project or (self.search == .result and
                self.search_revision == self.query.?.revision and !self.submit_search))
            {
                ui.text(c, locale.text(.navigation_no_results), .{ .color = c.theme.muted });
            }
            return null;
        }
        if (self.mode == .files and self.initial_focus) {
            self.selected = initialFileFocus(space, results, position);
            self.initial_focus = false;
        }
        self.selected = @min(self.selected, results.len - 1);
        if (field.navigation) |direction| {
            self.last_hit_click = null;
            const wrap = self.mode != .project or space.editor_settings.flag(.search_wrap, null);
            self.selected = switch (direction) {
                .up => if (self.selected > 0) self.selected - 1 else if (wrap) results.len - 1 else 0,
                .down => if (self.selected + 1 < results.len) self.selected + 1 else if (wrap) 0 else self.selected,
            };
        }
        var selection: ?Selection = if (field.submitted and !self.submit_search) results[self.selected] else null;
        if (modal_id != null and selection != null) return selection;
        const is_project = self.mode == .project;
        const prefs = &space.editor_settings;
        const extra: usize = if (is_project) @intFromFloat(prefs.number(.expand_excerpt_lines, null)) else 0;
        if (is_project) {
            const actions = if (modal_id == null) ui.div(c).gap(c.theme.controls.gap) else ui.div(c).row().gap(c.theme.controls.gap);
            defer actions.end();
            if (ui.button(c, if (locale == .zh_cn) "打开所选结果" else "Open selected result", .{ .key = "open-search-result" }).clicked) {
                if (modal_id != null) return results[self.selected];
                selection = results[self.selected];
            }
            if (extra > 0 and ui.button(c, if (self.expanded)
                (if (locale == .zh_cn) "收起上下文" else "Collapse context")
            else
                (if (locale == .zh_cn) "展开上下文" else "Expand context"), .{ .key = "expand-search-context" }).clicked)
            {
                self.expanded = !self.expanded;
                self.reveal_pending = true;
            }
        }

        const m = c.theme.controls;
        const base_row_h = @max(24, c.theme.font_size * 1.5) + 2 * m.inset;
        const context: usize = if (is_project) @intFromFloat(prefs.number(.excerpt_context_lines, null)) else 0;
        const line_h = c.text.lineHeight(.{ .size = c.theme.font_size });
        const radius = @min(32, context + if (self.expanded) extra else 0);
        const row_h = if (is_project) @max(base_row_h, line_h * @as(f32, @floatFromInt(2 + 2 * radius)) + 2 * m.inset) else base_row_h;
        const reserve: f32 = if (!is_project) 58 else if (modal_id != null) 153 else 3 * (line_h + 2 * m.button_pad_y + m.gap) + 2 * line_h;
        const reveal: ?ui.ListReveal = if (self.reveal_pending or field.changed or field.navigation != null)
            .{ .index = self.selected, .alignment = if (is_project and prefs.flag(.search_center_on_match, null)) .center else .minimum }
        else
            null;
        const list = ui.virtualListScroll(c, "navigation-results", results.len, row_h, @max(base_row_h, height - reserve), reveal);
        if (list.stop != 0) self.reveal_pending = false;
        defer list.end();
        for (results[list.first..list.stop], list.first..) |item, index| {
            if (row(c, locale, space, item, index, row_h, self.selected == index, radius)) {
                if (item == .hit) {
                    const same_row = self.last_hit_click == index;
                    self.last_hit_click = index;
                    self.selected = index;
                    if (!same_row or !c.input.double_click or space.editor_settings.choice(editor.DoubleClick, .double_click_in_multibuffer, null) == .select) continue;
                }
                return item;
            }
        }
        return selection;
    }

    fn projectMatches(
        self: *Picker,
        c: *ui.Context,
        locale: i18n.Locale,
        query: []const u8,
        changed: bool,
        submitted: bool,
        on_type: bool,
    ) []const Selection {
        const valid = query.len != 0 and query.len <= project.max_search_query;
        const start = ui.button(c, locale.text(.project_search_start), .{
            .key = "start-search",
            .disabled = !valid,
        }).clicked;
        const current = self.search_revision == self.query.?.revision;
        if (valid and (start or (submitted and (!current or self.search != .result)) or
            (on_type and !current and self.autoSearchReady(c))))
        {
            self.submit_search = true;
            return &.{};
        }
        if (current and self.search == .invalid_regex) {
            ui.text(c, if (locale == .zh_cn) "正则表达式无效" else "Invalid regular expression", .{ .color = c.theme.muted });
            return &.{};
        }
        const notice: ?i18n.Message = if (query.len > project.max_search_query)
            .project_search_long
        else if (changed or !current)
            .project_search_prompt
        else switch (self.search) {
            .idle => .project_search_prompt,
            .running => .project_search_running,
            .failed => .project_search_failed,
            .invalid_regex => unreachable,
            .result => |result| if (result.limited) .project_search_limited else null,
        };
        if (notice) |message| ui.text(c, locale.text(message), .{ .color = c.theme.muted, .wrap = true });
        if (changed or !current or self.search != .result) return &.{};
        const hits = self.search.result.hits;
        const out = c.alloc().alloc(Selection, hits.len) catch @panic("search result rows");
        for (hits, out) |hit, *slot| slot.* = .{ .hit = hit };
        return out;
    }

    fn autoSearchReady(self: *const Picker, c: *ui.Context) bool {
        const remaining = search_debounce_ms -| (c.time_ms -| self.query_changed_at);
        if (remaining == 0) return true;
        const delay: u32 = @intCast(remaining);
        c.frame_after_ms = @min(c.frame_after_ms orelse delay, delay);
        return false;
    }
};

fn fileMatches(
    allocator: std.mem.Allocator,
    space: *const Workspace,
    query: []const u8,
    position: ?document.Position,
) []const Selection {
    const include_ignored = finderIncludesIgnored(space);
    const entries = if (include_ignored) space.finder_entries orelse space.entries else space.entries;
    var results: std.ArrayList(Selection) = .empty;
    for (entries) |entry| {
        if (entry.kind == .file and (include_ignored or !entry.ignored) and matches(entry.relative_path, query)) {
            results.append(allocator, .{ .file = .{ .path = entry.relative_path, .position = position } }) catch
                @panic("file finder rows");
        }
    }
    return results.items;
}

pub fn finderIncludesIgnored(space: *const Workspace) bool {
    return switch (space.editor_settings.choice(editor.search_files.IncludeIgnored, .finder_include_ignored, null)) {
        .all => true,
        .indexed => false,
        .smart => space.entries.len != 0 and space.entries[0].depth == 0 and space.entries[0].ignored,
    };
}

fn initialFileFocus(space: *const Workspace, results: []const Selection, position: ?document.Position) usize {
    if (position != null or results.len < 2 or !space.editor_settings.flag(.finder_skip_active, null)) return 0;
    const active = space.selection orelse return 0;
    return @intFromBool(std.mem.eql(u8, results[0].file.path, active));
}

fn recentMatches(c: *ui.Context, paths: []const []const u8, query: []const u8) []const Selection {
    var results: std.ArrayList(Selection) = .empty;
    for (paths) |path| {
        if (matches(path, query)) results.append(c.alloc(), .{ .recent = path }) catch
            @panic("recent project rows");
    }
    return results.items;
}

fn commandMatches(
    c: *ui.Context,
    locale: i18n.Locale,
    available: menu.Commands,
    query: []const u8,
) []const Selection {
    var results: std.ArrayList(Selection) = .empty;
    var commands = available.iterator();
    while (commands.next()) |command| {
        if (command == .command_palette or !matches(locale.text(command.label()), query)) continue;
        results.append(c.alloc(), .{ .command = command }) catch @panic("command picker rows");
    }
    return results.items;
}

/// Matches a case-insensitive subsequence, treating both path separators alike.
pub fn matches(text: []const u8, query: []const u8) bool {
    var index: usize = 0;
    for (text) |ch| {
        if (index == query.len) return true;
        const wanted = if (query[index] == '\\') '/' else query[index];
        const actual = if (ch == '\\') '/' else ch;
        if (std.ascii.toLower(actual) == std.ascii.toLower(wanted)) index += 1;
    }
    return index == query.len;
}

fn row(
    c: *ui.Context,
    locale: i18n.Locale,
    space: *const Workspace,
    item: Selection,
    index: usize,
    height: f32,
    selected: bool,
    radius: usize,
) bool {
    const m = c.theme.controls;
    const label = switch (item) {
        .file => |file| file.path,
        .recent => |path| c.alloc().dupe(u8, path) catch @panic("recent project label"),
        .command => |command| locale.text(command.label()),
        .hit => |hit| c.alloc().print("{s}:{d}", .{ hit.path, hit.line + 1 }) catch
            @panic("search result label"),
    };
    switch (item) {
        .command => c.key(@tagName(item.command)),
        .hit => c.keyInt(index),
        else => c.key(label),
    }
    const box = ui.div(c).row().wFull().h(height).shrink(0).gap(m.gap)
        .itemsCenter().px(m.gap).rounded(c.theme.radius).clip();
    defer box.end();
    const response = box.interact(.{ .name = label, .focusable = false, .preserve_focus = item == .hit });
    c.node(box.index).semantic = .{ .button = .{ .selected = selected } };
    if (selected or response.hovered) _ = box.bg(c.theme.surface_hover);
    switch (item) {
        .command => ui.text(c, label, .{ .truncate = true }),
        .file => |file| {
            const path = file.path;
            const name = std.Io.Dir.path.basename(path);
            if (space.editor_settings.flag(.finder_file_icons, null)) space.icons.file(c, name);
            ui.text(c, name, .{ .truncate = true });
            if (std.mem.lastIndexOfScalar(u8, path, '/')) |slash| {
                ui.text(c, path[0..slash], .{ .color = c.theme.muted, .truncate = true });
            }
        },
        .recent => {
            ui.icon(c, .folder, null);
            ui.text(c, label, .{ .truncate = true });
        },
        .hit => |hit| {
            const column = ui.div(c).wFull().hFull().itemsStart().py(m.inset).clip();
            defer column.end();
            ui.text(c, label, .{ .truncate = true });
            const style: ui.TextOptions = .{ .mono = true, .truncate = true };
            const kept = c.alloc().dupe(u8, hit.context) catch @panic("result context");
            var lines = std.mem.splitScalar(u8, kept, '\n');
            var line: usize = 0;
            while (lines.next()) |text| : (line += 1) {
                if (line + radius < hit.context_before or line > hit.context_before + radius) continue;
                ui.text(c, if (line == hit.context_before)
                    c.alloc().dupe(u8, hit.excerpt) catch @panic("result excerpt")
                else
                    std.mem.trimEnd(u8, text, "\r"), style);
            }
        },
    }
    return response.clicked;
}

/// Shared availability rules for the menu, palette and shortcuts.
pub fn enabled(s: *const @import("root.zig").Shell) menu.Commands {
    var commands: menu.Commands = .full;
    if (s.icon_picker.catalog.len == 0) commands.remove(.select_icon_theme);
    if (s.workspace.status == .absent) commands.remove(.close_project);
    if (!s.workspace.canRevealSelection()) commands.remove(.reveal_file);
    if (s.workspace.selection == null) commands.remove(.copy_relative_path);
    if (s.workspace.status != .ready) {
        commands.remove(.go_to_file);
        commands.remove(.find_project);
    }
    if (!s.canCloseActive()) commands.remove(.close_editor);
    if (s.active_tab != .workspace or s.workspace.edit == null or s.workspace.masked or s.workspace.edit_read_only) commands.remove(.save_as);
    if (s.active_tab != .workspace or s.workspace.documentSnapshot() == null) {
        commands.remove(.find_document);
        commands.remove(.go_to_line);
    }
    if (!s.center.canStep(s, false)) commands.remove(.go_back);
    if (!s.center.canStep(s, true)) commands.remove(.go_forward);
    return commands;
}

test "file finder honors indexed, all and smart scopes without dropping the active row" {
    const t = std.testing;
    const rows = [_]project.Entry{
        .{ .id = "", .relative_path = "", .name = "", .kind = .directory, .parent = null, .depth = 0 },
        .{ .id = "a.txt", .relative_path = "a.txt", .name = "a.txt", .kind = .file, .parent = 0, .depth = 1 },
        .{ .id = "b.txt", .relative_path = "b.txt", .name = "b.txt", .kind = .file, .parent = 0, .depth = 1 },
        .{ .id = "ignored.txt", .relative_path = "ignored.txt", .name = "ignored.txt", .kind = .file, .parent = 0, .depth = 1, .ignored = true },
    };
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var space: Workspace = .{ .entries = &rows, .finder_entries = &rows, .selection = "a.txt" };
    const setting = @backingInt(editor.Id.finder_include_ignored);
    const indexed = fileMatches(arena.allocator(), &space, "txt", null);
    try t.expectEqual(@as(usize, 2), indexed.len);
    try t.expectEqualStrings("a.txt", indexed[0].file.path);
    try t.expectEqual(@as(usize, 1), initialFileFocus(&space, indexed, null));
    try t.expectEqual(@as(usize, 0), initialFileFocus(&space, indexed, .{ .line = 0, .column = 0 }));
    const skip = @backingInt(editor.Id.finder_skip_active);
    space.editor_settings.global[skip] = .{ .flag = false };
    try t.expectEqual(@as(usize, 0), initialFileFocus(&space, indexed, null));
    space.editor_settings.global[setting] = .{ .choice = @backingInt(editor.search_files.IncludeIgnored.all) };
    try t.expectEqual(@as(usize, 3), fileMatches(arena.allocator(), &space, "txt", null).len);
    var ignored_root = rows;
    ignored_root[0].ignored = true;
    space.entries = &ignored_root;
    space.editor_settings.global[setting] = .{ .choice = @backingInt(editor.search_files.IncludeIgnored.smart) };
    try t.expectEqual(@as(usize, 3), fileMatches(arena.allocator(), &space, "txt", null).len);
    space.editor_settings.global[setting] = .{ .choice = @backingInt(editor.search_files.IncludeIgnored.indexed) };
    try t.expectEqual(@as(usize, 2), fileMatches(arena.allocator(), &space, "txt", null).len);
}

test "project search waits for typing to settle but submits immediately on Enter" {
    const t = std.testing;
    const Model = struct {
        picker: Picker = .{},
        space: Workspace = .{},

        fn draw(model: *@This(), c: *ui.Context) void {
            _ = model.picker.draw(c, .en, &model.space, .full, &.{});
        }
    };
    var model: Model = .{};
    defer model.picker.deinit();
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 800, .h = 550 } });
    defer tester.deinit();
    const view = ui.View.init(&model, Model.draw);
    model.picker.openFor(.project);
    tester.frame(view);
    tester.typeText("first");
    try t.expect(!model.picker.submit_search);
    tester.ctx.time_ms += search_debounce_ms - 1;
    tester.frame(view);
    try t.expect(!model.picker.submit_search);
    tester.ctx.time_ms += 1;
    tester.frame(view);
    try t.expect(model.picker.submit_search);

    model.space.editor_settings.global[@backingInt(editor.Id.search_on_type)] = .{ .flag = false };
    model.picker.openFor(.project);
    tester.frame(view);
    tester.typeText("second");
    tester.ctx.time_ms += search_debounce_ms;
    tester.frame(view);
    try t.expect(!model.picker.submit_search);
    tester.key(.enter, .{});
    try t.expect(model.picker.submit_search);
}

test "project search dock opens a result without dismissing or resetting the picker" {
    const t = std.testing;
    const Model = struct {
        picker: Picker = .{ .mode = .project },
        space: Workspace = .{},
        picked: ?Selection = null,

        fn draw(model: *@This(), c: *ui.Context) void {
            if (model.picker.drawDock(c, .en, &model.space, 320)) |selection| model.picked = selection;
        }
    };
    var model: Model = .{};
    defer model.picker.deinit();
    model.picker.query = .init(t.allocator);
    try model.picker.query.?.setText("match");
    model.picker.search_revision = model.picker.query.?.revision;
    model.picker.search = .{ .result = .{
        .arena = .init(t.allocator),
        .hits = &.{
            .{ .path = "first.txt", .line = 0, .excerpt = "match", .context = "match" },
            .{ .path = "second.txt", .line = 1, .excerpt = "match", .context = "match" },
        },
    } };
    model.picker.selected = 1;
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 270, .h = 360 } });
    defer tester.deinit();
    const view = ui.View.init(&model, Model.draw);
    tester.frame(view);
    try tester.click("Open selected result");
    try t.expectEqualStrings("second.txt", model.picked.?.hit.path);
    tester.frame(view);
    try t.expectEqual(@as(usize, 1), model.picker.selected);
    try t.expectEqualStrings("match", model.picker.query.?.text());
    try t.expect(!model.picker.open);
}
