//! Read-only file, command and project search pickers. I/O stays with the host.
const std = @import("std");
const ui = @import("zigui_ui");
const i18n = @import("autocode_i18n");
const project = @import("autocode_project_contract");
const Workspace = @import("workspace.zig").Workspace;
const menu = @import("app_menu.zig");
const document = @import("document_nav.zig");

pub const Hit = project.SearchResult.Hit;
pub const Mode = enum { files, commands, project, recent };
pub const Selection = union(enum) {
    file: struct { path: []const u8, position: ?document.Position },
    recent: []const u8,
    command: menu.Command,
    hit: Hit,
};

pub const Picker = struct {
    mode: Mode = .files,
    open: bool = false,
    query: ?ui.EditBuffer = null,
    selected: usize = 0,
    submit_search: bool = false,
    last_hit_click: ?usize = null,
    expanded: bool = false,
    reveal_pending: bool = true,
    picked_hit: ?Hit = null,
    search_revision: ?u64 = null,
    search: union(enum) { idle, running, failed, result: project.SearchResult } = .idle,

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
        const dialog = ui.dialog(c, "navigation-picker", &self.open, .{ .w = 640, .h = 365 }) orelse
            return null;
        defer dialog.end();
        dialog.setName(title);
        const first = self.query == null;
        if (first) self.query = .init(c.gpa);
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
        if (c.focus == 0) c.setFocus(c.preferredFocusWithin(dialog.panel.id()) orelse 0);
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
        if (field.changed) self.selected = 0;
        const results: []const Selection = switch (self.mode) {
            .files => fileMatches(c, space.entries, filter, position),
            .commands => commandMatches(c, locale, available, filter),
            .project => self.projectMatches(c, locale, query, field.changed, field.submitted),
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
        self.selected = @min(self.selected, results.len - 1);
        if (field.navigation) |direction| {
            self.last_hit_click = null;
            self.selected = switch (direction) {
                .up => (self.selected + results.len - 1) % results.len,
                .down => (self.selected + 1) % results.len,
            };
        }
        if (field.submitted and !self.submit_search) {
            dialog.dismiss();
            return results[self.selected];
        }
        const is_project = self.mode == .project;
        const prefs = &space.editor_settings;
        const extra: usize = if (is_project) @intFromFloat(prefs.number(.expand_excerpt_lines, null)) else 0;
        if (is_project) {
            const actions = ui.div(c).row().gap(c.theme.controls.gap);
            defer actions.end();
            if (ui.button(c, if (locale == .zh_cn) "打开所选结果" else "Open selected result", .{ .key = "open-search-result" }).clicked) {
                dialog.dismiss();
                return results[self.selected];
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
        const reserve = if (self.mode == .project) 153 else @as(f32, 58);
        const reveal = if (self.reveal_pending or field.changed or field.navigation != null)
            self.selected
        else
            null;
        const list = ui.virtualListReveal(c, "navigation-results", results.len, row_h, @max(base_row_h, @min(c.size.h, 365) - reserve), reveal);
        if (list.stop != 0) self.reveal_pending = false;
        defer list.end();
        for (results[list.first..list.stop], list.first..) |item, index| {
            if (row(c, locale, space, item, row_h, self.selected == index, radius)) {
                if (item == .hit) {
                    const same_row = self.last_hit_click == index;
                    self.last_hit_click = index;
                    self.selected = index;
                    const editor = @import("autocode_settings_contract").editor;
                    if (!same_row or !c.input.double_click or space.editor_settings.choice(editor.DoubleClick, .double_click_in_multibuffer, null) == .select) continue;
                }
                dialog.dismiss();
                return item;
            }
        }
        return null;
    }

    fn projectMatches(
        self: *Picker,
        c: *ui.Context,
        locale: i18n.Locale,
        query: []const u8,
        changed: bool,
        submitted: bool,
    ) []const Selection {
        const valid = query.len != 0 and query.len <= project.max_search_query;
        const start = ui.button(c, locale.text(.project_search_start), .{
            .key = "start-search",
            .disabled = !valid,
        }).clicked;
        const current = self.search_revision == self.query.?.revision;
        if (valid and (start or (submitted and (!current or self.search != .result)))) {
            self.submit_search = true;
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
            .result => |result| if (result.limited) .project_search_limited else null,
        };
        if (notice) |message| ui.text(c, locale.text(message), .{ .color = c.theme.muted });
        if (changed or !current or self.search != .result) return &.{};
        const hits = self.search.result.hits;
        const out = c.alloc().alloc(Selection, hits.len) catch @panic("search result rows");
        for (hits, out) |hit, *slot| slot.* = .{ .hit = hit };
        return out;
    }
};

fn fileMatches(
    c: *ui.Context,
    entries: []const project.Entry,
    query: []const u8,
    position: ?document.Position,
) []const Selection {
    var results: std.ArrayList(Selection) = .empty;
    for (entries) |entry| {
        if (entry.kind == .file and matches(entry.relative_path, query)) {
            results.append(c.alloc(), .{ .file = .{ .path = entry.relative_path, .position = position } }) catch
                @panic("file finder rows");
        }
    }
    return results.items;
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
    c.key(if (item == .command) @tagName(item.command) else label);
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
            space.icons.file(c, name);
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
                else std.mem.trimEnd(u8, text, "\r"), style);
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
    if (!s.center.canStep(false) or s.workspace.open_request != null) commands.remove(.go_back);
    if (!s.center.canStep(true) or s.workspace.open_request != null) commands.remove(.go_forward);
    return commands;
}
