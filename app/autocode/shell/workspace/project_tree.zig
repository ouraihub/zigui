//! Project panel view over the host's project snapshot (reference: Autocode project_panel).
const std = @import("std");
const ui = @import("zigui_ui");
const Entry = @import("autocode_project_contract").Entry;
const Locale = @import("autocode_i18n").Locale;
const E = @import("autocode_settings_contract").editor;
const P = E.panels;
const Workspace = @import("workspace.zig").Workspace;
const projection = @import("project_tree_rows.zig");
const actions = @import("project_tree_actions.zig");

pub const State = struct {
    pub const Request = actions.Request;
    // Own expansion keys: a replacement snapshot can free all of its paths.
    expanded: projection.Expanded = .empty,
    root_closed: bool = false,
    rows: std.ArrayList(projection.Row) = .empty,
    options_key: ?u64 = null,
    width_probe: ?struct { em_indent: f32, row: projection.Row } = null,
    pending: ?struct { index: usize, selection_address: usize, focus: bool } = null,
    picked: ui.Id = 0,
    last_click: ui.Id = 0,
    hover: ?struct { id: ui.Id, since: u64 } = null,
    actions: actions.State = .{},
    drop_pane: ?ui.Id = null,

    pub fn deinit(self: *State, gpa: std.mem.Allocator) void {
        var keys = self.expanded.keyIterator();
        while (keys.next()) |key| gpa.free(key.*);
        self.expanded.deinit(gpa);
        self.rows.deinit(gpa);
        self.actions.deinit(gpa);
    }

    pub fn setEntries(self: *State, entries: []const Entry, selection: ?[]const u8) void {
        self.options_key = null;
        if (self.pending) |*pending| {
            if (selection) |path| {
                if (@intFromPtr(path.ptr) == pending.selection_address) {
                    if (fileIndex(entries, path)) |index| {
                        pending.index = index;
                        return;
                    }
                }
            }
            self.pending = null;
        }
    }

    pub fn canReveal(_: *const State, entries: []const Entry, selection: ?[]const u8, prefs: *const E.Settings) bool {
        const index = fileIndex(entries, selection orelse return false) orelse return false;
        return isRevealable(entries, index, projection.Options.read(prefs), false);
    }

    pub fn reveal(self: *State, gpa: std.mem.Allocator, entries: []const Entry, selection: ?[]const u8, prefs: *const E.Settings, focus: bool) bool {
        const path = selection orelse return false;
        const index = fileIndex(entries, path) orelse return false;
        if (!isRevealable(entries, index, projection.Options.read(prefs), !focus)) return false;
        var parent = entries[index].parent;
        while (parent) |p| : (parent = entries[p].parent) {
            const id = entries[p].id;
            if (id.len == 0) {
                if (self.root_closed) self.options_key = null;
                self.root_closed = false;
            } else if (!self.expanded.contains(id)) {
                self.expand(gpa, id);
                self.options_key = null;
            }
        }
        const address = @intFromPtr(path.ptr);
        const pending_focus = if (self.pending) |old| old.selection_address == address and old.focus else false;
        self.pending = .{ .index = index, .selection_address = address, .focus = focus or pending_focus };
        self.picked = 0;
        return true;
    }

    fn expand(self: *State, gpa: std.mem.Allocator, id: []const u8) void {
        const key = gpa.dupe(u8, id) catch oom();
        self.expanded.putNoClobber(gpa, key, {}) catch oom();
    }

    fn toggle(self: *State, gpa: std.mem.Allocator, id: []const u8) void {
        self.options_key = null;
        if (id.len == 0) {
            self.root_closed = !self.root_closed;
        } else if (self.expanded.fetchRemove(id)) |old| {
            gpa.free(old.key);
        } else self.expand(gpa, id);
    }

    fn revealRow(self: *State, entries: []const Entry, selection: ?[]const u8, opts: projection.Options) ?usize {
        const pending = self.pending orelse return null;
        if (selection) |path| {
            if (@intFromPtr(path.ptr) == pending.selection_address and pending.index < entries.len and
                std.mem.eql(u8, path, entries[pending.index].id) and isRevealable(entries, pending.index, opts, !pending.focus))
            {
                for (self.rows.items, 0..) |row, i| if (row.index == pending.index) return i;
            }
        }
        self.pending = null;
        return null;
    }
};

fn fileIndex(entries: []const Entry, path: []const u8) ?usize {
    for (entries, 0..) |entry, i| {
        if (entry.kind == .file and std.mem.eql(u8, entry.id, path)) return i;
    }
    return null;
}

fn isRevealable(entries: []const Entry, index: usize, opts: projection.Options, automatic: bool) bool {
    var current: ?usize = index;
    while (current) |i| : (current = if (entries[i].parent) |p| p else null) {
        const entry = entries[i];
        if (opts.excluded(entry) or (automatic and entry.ignored) or entry.lazy) return false;
    }
    return true;
}

pub fn draw(space: *Workspace, c: *ui.Context, locale: Locale, height: f32) void {
    const state = &space.tree_state;
    defer state.actions.dialog(c, locale);
    defer if (c.input.released or !c.input.pointer_down or !c.window_active) state.actions.clearDrag(c.gpa);
    const control_height = state.actions.header(c, locale);
    const prefs = &space.editor_settings;
    const options = projection.Options.read(prefs);
    const key = options.key();
    if (state.options_key != key) {
        projection.build(&state.rows, c.gpa, c.alloc(), space.entries, &state.expanded, state.root_closed, options);
        state.width_probe = null;
        state.options_key = key;
    }
    const reveal = state.revealRow(space.entries, space.selection, options);
    if (state.rows.items.len == 0) {
        state.hover = null;
        return ui.text(c, locale.text(.empty_tree), .{ .color = c.theme.muted, .wrap = true });
    }

    const horizontal = prefs.flag(.project_panel_scrollbar_horizontal_scroll, null);
    const comfy = prefs.choice(P.EntrySpacing, .project_panel_entry_spacing, null) == .comfortable;
    const m = c.theme.controls;
    const row_h = @max(1.4 * c.theme.font_size, m.icon_size + 2 * m.inset) + if (comfy) m.inset else 0;
    const sticky = prefs.flag(.project_panel_sticky_scroll, null);
    const list = ui.virtualListScroll(c, "workspace-tree", state.rows.items.len, row_h, @max(0, height - control_height - if (horizontal) m.gap else 0), if (reveal) |index| .{ .index = index, .alignment = if (sticky) .center else .minimum } else null);
    if (horizontal) _ = list.area.viewport.scrollBoth();
    const over_list = c.window_active and if (c.rectOf(list.area.row.id())) |rect|
        (ui.Rect{ .x = rect.x, .y = rect.y, .w = rect.w, .h = rect.h + if (horizontal) m.gap else 0 }).contains(c.input.pointer)
    else
        false;
    const bar = if (prefs.get(.project_panel_scrollbar_show, null)) |value|
        @as(E.ShowScrollbar, @fromBackingInt(@intCast(value.choice)))
    else
        prefs.choice(E.ShowScrollbar, .scrollbar_show, null);
    const show_bar = switch (bar) {
        .always => true,
        .never => false,
        .auto, .system => over_list or !space.system_auto_hide_scrollbars,
    };
    defer {
        list.endWithScrollbar(show_bar);
        if (horizontal) list.area.horizontalScrollbar(show_bar, if (locale == .en) "Horizontal scroll thumb" else "水平滚动滑块");
    }

    const style: Style = .{
        .horizontal = horizontal,
        .row_h = row_h,
        .root_name = space.tree_root_name orelse ".",
        .step = prefs.number(.project_panel_indent_size, null),
        .guides = prefs.choice(P.ShowIndentGuides, .project_panel_indent_guides_show, null) == .always,
        .file_icons = prefs.flag(.project_panel_file_icons, null),
        .folder_indicator = prefs.choice(P.FolderIndicator, .project_panel_folder_indicator, null),
        .bold = prefs.flag(.project_panel_bold_folder_labels, null),
        .double_click = prefs.choice(P.ProjectOpenMode, .project_panel_open_mode, null) == .double_click,
        .allow_drag = prefs.flag(.project_panel_drag_and_drop, null),
    };
    const delay: ?u64 = switch (prefs.choice(P.TitleTooltipDelay, .project_panel_title_tooltip_delay, null)) {
        .default => P.default_tooltip_delay_ms,
        .custom => @intFromFloat(prefs.number(.project_panel_title_tooltip_delay_ms, null)),
        .disabled => null,
    };
    var hovered = false;
    for (state.rows.items[list.first..list.stop], list.first..) |item, i| {
        const r = drawRow(space, c, item, style, null);
        if (reveal == i) {
            if (state.pending.?.focus) c.setFocus(r.id);
            state.pending = null;
        }
        if (delay) |ms| if (c.window_active and !c.input.pointer_down and c.hot == r.id) {
            hovered = true;
            if (state.hover == null or state.hover.?.id != r.id) state.hover = .{ .id = r.id, .since = c.time_ms };
            const elapsed = c.time_ms -| state.hover.?.since;
            if (elapsed < ms) {
                const remaining: u32 = @intCast(ms - elapsed);
                c.frame_after_ms = @min(c.frame_after_ms orelse remaining, remaining);
            } else {
                const path = space.entries[item.index].relative_path;
                ui.tooltip(c, r.id, if (path.len > 0) path else style.root_name);
            }
        };
    }
    if (!hovered) state.hover = null;
    if (horizontal and list.first < list.stop) reserveWidth(space, c, style);
    if (sticky and list.first < list.stop) drawSticky(space, c, list.area.viewport.id(), list.area.height, list.first, style);
}

fn drawSticky(space: *Workspace, c: *ui.Context, viewport: ui.Id, height: f32, first: usize, style: Style) void {
    const rows = space.tree_state.rows.items;
    // Nearest ancestors first; reserve most of the viewport for scrolling items.
    var parents: [3]usize = undefined;
    const limit: usize = @intFromFloat(@min(float(parents.len), @floor(height / (3 * style.row_h))));
    var count: usize = 0;
    var parent = rows[first].parent;
    while (count < limit) : (count += 1) {
        const i = parent orelse break;
        parents[count] = i;
        parent = rows[i].parent;
    }
    const rect = c.rectOf(viewport) orelse return;
    const scroll = c.scrollOffset(viewport);
    const max_y = @max(0, float(rows.len) * style.row_h - height);
    var y = @min(max_y, scroll.y);
    while (count > 0) {
        count -= 1;
        _ = drawRow(space, c, rows[parents[count]], style, .{ .w = rect.w + scroll.x, .y = y });
        y += style.row_h;
    }
}

/// A width probe from the whole projection, so changing the virtual row range does not
/// collapse the horizontal extent when its longest label scrolls out of view.
fn reserveWidth(space: *Workspace, c: *ui.Context, style: Style) void {
    const state = &space.tree_state;
    const em_indent = style.step / @max(1, c.theme.font_size);
    if (state.width_probe == null or state.width_probe.?.em_indent != em_indent) {
        var widest: f32 = -1;
        for (state.rows.items) |row| {
            const label = row.label(space.entries, style.root_name);
            const count = std.unicode.utf8CountCodepoints(label) catch label.len;
            const estimate = float(row.depth) * em_indent + float(count) * 0.6;
            if (estimate <= widest) continue;
            widest = estimate;
            state.width_probe = .{ .em_indent = em_indent, .row = row };
        }
    }
    const row = state.width_probe.?.row;
    const folder = space.entries[row.index].kind == .directory;
    const m = c.theme.controls;
    const slots: f32 = if (style.folder_indicator == .both) 2 else 1;
    const width = float(row.depth) * style.step + slots * (m.icon_size + m.inset) + 2 * m.inset +
        c.text.width(row.label(space.entries, style.root_name), c.theme.textStyle(.{ .weight = if (folder and style.bold) .bold else null }));
    ui.div(c).w(width).h(0).end();
}

fn float(n: usize) f32 {
    return @floatFromInt(n);
}

const Style = struct {
    horizontal: bool,
    row_h: f32,
    root_name: []const u8,
    step: f32,
    guides: bool,
    file_icons: bool,
    folder_indicator: P.FolderIndicator,
    bold: bool,
    double_click: bool,
    allow_drag: bool,
};

fn drawRow(space: *Workspace, c: *ui.Context, item: projection.Row, style: Style, pinned: ?struct { w: f32, y: f32 }) ui.input.Interaction {
    const state = &space.tree_state;
    const entry = space.entries[item.index];
    const folder = entry.kind == .directory;
    const closed = folder and (entry.lazy or (if (entry.id.len == 0) state.root_closed else !state.expanded.contains(entry.id)));
    const active = if (space.selection) |path| std.mem.eql(u8, path, entry.id) else false;
    const label = item.label(space.entries, style.root_name);
    const m = c.theme.controls;
    c.key(entry.id);
    const row = ui.div(c).row().wFull().h(style.row_h).shrink(0).px(m.inset).gap(m.inset).itemsCenter().clip();
    if (pinned) |p| _ = row.absolute(0, p.y).w(p.w).bg(c.theme.panel_background orelse c.theme.surface);
    defer row.end();
    const it = row.interact(.{ .name = if (entry.id.len == 0) label else entry.id });
    const handled = state.actions.row(c, entry, it, style.allow_drag);
    if (handled) state.picked = it.id;
    if (it.clicked and !handled) {
        const pointer = c.released_active == it.id;
        const double = pointer and c.input.double_click and state.last_click == it.id;
        state.last_click = if (pointer) it.id else 0;
        state.picked = it.id;
        if (folder) {
            if (!double) {
                if (entry.lazy) space.expand_request = entry.id else state.toggle(c.gpa, entry.id);
            }
        } else if (!style.double_click or double or !pointer) {
            space.open_request = entry.id;
            space.open_source = if (double or !pointer) .direct else .project_panel;
        }
    }
    const selected = if (state.picked != 0) state.picked == it.id else active;
    c.node(row.index).semantic = .{ .button = .{ .selected = selected } };
    if (it.pressed or selected) {
        _ = row.bg(c.theme.tab_selected_background orelse c.theme.surface_pressed);
    } else if (it.hovered) _ = row.bg(c.theme.surface_hover);
    if (c.focus == it.id) _ = row.border(c.theme.focus, m.stroke);
    const indent = float(item.depth) * style.step;
    if (indent > 0) {
        const guide = ui.div(c).w(@max(0, indent - m.inset)).hFull().shrink(0);
        defer guide.end();
        if (style.guides) for (0..item.depth) |level| {
            const offset = (float(level) + 0.5) * style.step;
            c.keyInt(level);
            ui.div(c).absolute(offset, 0).size(m.stroke, style.row_h).bg(c.theme.border).end();
        };
    }
    if (style.folder_indicator == .both) {
        if (folder) space.icons.chevron(c, !closed) else ui.div(c).w(m.icon_size).shrink(0).end();
    }
    if (folder) switch (style.folder_indicator) {
        .icon, .both => space.icons.folder(c, if (entry.id.len == 0) label else entry.name, !closed),
        .chevron => space.icons.chevron(c, !closed),
    } else if (style.file_icons) {
        space.icons.file(c, entry.name);
    } else {
        ui.div(c).w(m.icon_size).shrink(0).end();
    }
    var decoration: Decoration = .{};
    if (active and !space.masked and !space.edit_private) decoration = Decoration.forActive(space, c);
    const opts: ui.TextOptions = .{
        .truncate = !style.horizontal,
        .weight = if (folder and style.bold) .bold else null,
        .color = decoration.diagnostic orelse decoration.git orelse if (entry.ignored) c.theme.muted else null,
    };
    ui.text(c, label, opts);
    if (!folder and @import("../editor/document_tabs.zig").isDraft(entry.id, space.drafts)) ui.text(c, "•", .{ .color = c.theme.accent });
    if (decoration.badge) |badge| ui.text(c, badge, .{ .color = decoration.diagnostic });
    if (decoration.git_indicator) ui.text(c, "M", .{ .color = decoration.git });
    return it;
}

const Decoration = struct {
    diagnostic: ?ui.Color = null,
    badge: ?[]const u8 = null,
    git: ?ui.Color = null,
    git_indicator: bool = false,

    fn forActive(space: *const Workspace, c: *ui.Context) Decoration {
        const prefs = &space.editor_settings;
        var out: Decoration = .{};
        if (prefs.flag(.project_panel_git_status, null) and prefs.flag(.git_enable_status, null) and !prefs.flag(.git_disable_git, null)) if (space.git_markers) |marks| {
            // This is a file-vs-HEAD line diff, not an index or worktree status snapshot.
            if (marks.len > 0) {
                out.git = c.theme.accent;
                out.git_indicator = prefs.flag(.project_panel_git_status_indicator, null);
            }
        };
        const mode = prefs.choice(P.ShowDiagnostics, .project_panel_show_diagnostics, null);
        if (mode == .off) return out;
        if (space.edit) |edit| {
            const publication = space.lsp.diagnostic_publication orelse return out;
            if (publication.revision != edit.revision) return out;
        }
        var errors: usize = 0;
        var warnings: usize = 0;
        for (space.lsp.diagnostic_lines) |item| switch (item.severity) {
            .@"error" => errors += 1,
            .warning => if (mode == .all) {
                warnings += 1;
            },
            else => {},
        };
        if (errors > 0 or warnings > 0) {
            out.diagnostic = if (errors > 0) .hex(0xd35b5b) else .hex(0xc58a32);
            if (prefs.flag(.project_panel_diagnostic_badges, null)) {
                out.badge = std.fmt.allocPrint(c.alloc(), "{d}", .{errors + warnings}) catch oom();
            }
        }
        return out;
    }
};

fn oom() noreturn {
    @panic("workspace tree: out of memory");
}

test {
    _ = @import("project_tree_test.zig");
}
