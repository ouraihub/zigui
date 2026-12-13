//! Central navigation and pane layout. File I/O remains with the workbench host.
const std = @import("std");
const ui = @import("zigui_ui");
const shell = @import("../root.zig");
const Message = @import("autocode_i18n").Message;
const docs = @import("../editor/document_tabs.zig");
const tab_strip = @import("../editor/document_tab_strip.zig");
const pane_layout = @import("pane_layout.zig");

pub const PreviewSource = docs.Source;

pub const Tab = enum { overview, workspace, chat, extensions, keymap, settings_file };
const Target = union(Tab) {
    overview,
    workspace: ?[]const u8,
    chat: usize,
    extensions,
    keymap,
    settings_file,

    fn eql(a: Target, b: Target) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .overview, .extensions, .keymap, .settings_file => true,
            .chat => |id| id == b.chat,
            .workspace => |path| if (path) |p|
                if (b.workspace) |q| std.mem.eql(u8, p, q) else false
            else
                b.workspace == null,
        };
    }

    fn deinit(self: Target, gpa: std.mem.Allocator) void {
        if (self == .workspace) if (self.workspace) |path| gpa.free(path);
    }
};

const Direction = enum {
    left,
    right,
    up,
    down,

    fn label(self: Direction) Message {
        return switch (self) {
            .left => .split_left,
            .right => .split_right,
            .up => .split_up,
            .down => .split_down,
        };
    }
};

const capacity = 64;
const tabs_height: f32 = 32;
const toolbar_icon: f32 = 26;
const pane_min_width: f32 = 180;
const pane_min_height: f32 = 170;

pub const Center = struct {
    entries: [capacity]Target = undefined,
    count: usize = 0,
    cursor: usize = 0,
    split: ?struct { moved: Tab, direction: Direction } = null,
    zoomed: bool = false,
    split_menu: bool = false,
    tabs: docs.Tabs = .{},

    /// Releases path snapshots kept for navigation. Use the frame's long-lived allocator.
    pub fn deinit(self: *Center, gpa: std.mem.Allocator) void {
        for (self.entries[0..self.count]) |target| target.deinit(gpa);
        self.tabs.deinit(gpa);
        self.* = .{};
    }

    pub fn openDocument(self: *Center, app: *const shell.Shell, gpa: std.mem.Allocator, path: []const u8, source: PreviewSource) void {
        const space = &app.workspace;
        self.tabs.open(gpa, &space.editor_settings, path, space.selection, source, space.drafts) catch {};
    }

    pub fn setGitStatus(self: *Center, path: ?[]const u8, status: ?docs.GitStatus) void {
        if (self.tabs.find(path orelse return)) |i| self.tabs.list.items[i].git = status;
    }

    /// Returns true if the selection was handled, including refusing to close a draft.
    pub fn closeDocument(self: *Center, app: *shell.Shell, c: *ui.Context) bool {
        if (app.workspace.definition_results) |*results| {
            if (results.mode == .multi_buffer and results.open and results.active) {
                results.open = false;
                app.focus_request = .center;
                return true;
            }
        }
        const path = app.workspace.selection orelse return false;
        if (app.workspace.edit_dirty or docs.isDraft(path, app.workspace.drafts)) return true;
        const i = self.tabs.find(path) orelse return false;
        self.removeDocument(app, c.gpa, i, true);
        return true;
    }

    pub fn closeDeleted(self: *Center, app: *shell.Shell, gpa: std.mem.Allocator) void {
        const i = self.tabs.find(app.workspace.selection orelse return) orelse {
            app.hideWorkspace();
            return;
        };
        self.removeDocument(app, gpa, i, true);
    }

    pub fn removeDocument(self: *Center, app: *shell.Shell, gpa: std.mem.Allocator, i: usize, selected: bool) void {
        if (app.outline.pinned) |pin| {
            if (docs.samePath(pin.path, self.tabs.list.items[i].path)) app.outline.unpin();
        }
        // A queued activation may borrow this tab's owned path.
        if (app.workspace.open_request) |path| {
            if (path.ptr == self.tabs.list.items[i].path.ptr) app.workspace.open_request = null;
        }
        if (selected) {
            const policy = app.workspace.editor_settings.choice(docs.ClosePolicy, .tabs_activate_on_close, null);
            if (app.workspace.open_request == null) {
                if (self.tabs.replacement(i, policy)) |path| {
                    stageTab(app, path, .tab);
                } else app.hideWorkspace();
            }
        }
        self.tabs.remove(gpa, i);
    }

    fn record(self: *Center, gpa: std.mem.Allocator, target: Target) std.mem.Allocator.Error!void {
        if (self.count != 0 and self.entries[self.cursor].eql(target)) return;
        var copy = target;
        if (copy == .workspace) if (copy.workspace) |path| {
            copy.workspace = try gpa.dupe(u8, path);
        };
        const keep = if (self.count == 0) 0 else self.cursor + 1;
        for (self.entries[keep..self.count]) |entry| entry.deinit(gpa);
        self.count = keep;
        if (self.count == capacity) {
            self.entries[0].deinit(gpa);
            std.mem.copyForwards(Target, self.entries[0 .. capacity - 1], self.entries[1..]);
            self.count -= 1;
        }
        self.entries[self.count] = copy;
        self.cursor = self.count;
        self.count += 1;
    }

    /// Observes the settled central destination, not side-panel focus or visibility changes.
    pub fn observe(self: *Center, app: *const shell.Shell, c: *ui.Context) void {
        if (app.workspace.open_request != null) return;
        const target: Target = switch (app.active_tab) {
            .overview => .overview,
            .extensions => .extensions,
            .keymap => .keymap,
            .settings_file => .settings_file,
            .workspace => .{ .workspace = app.workspace.selection },
            .chat => .{ .chat = app.conversation.?.active },
        };
        const count = self.count;
        const cursor = self.cursor;
        self.record(c.gpa, target) catch {
            c.log.warn("app.navigation.record_failed", .{});
            return;
        };
        if (count != self.count or cursor != self.cursor) c.changed = true;
    }

    pub fn canStep(self: *const Center, app: *const shell.Shell, forward: bool) bool {
        return self.destination(app, forward) != null;
    }

    fn destination(self: *const Center, app: *const shell.Shell, forward: bool) ?usize {
        if (app.workspace.open_request != null) return null;
        var at = self.cursor;
        while (true) {
            if (forward) {
                if (at + 1 >= self.count) return null;
                at += 1;
            } else {
                if (at == 0) return null;
                at -= 1;
            }
            const target = self.entries[at];
            if (target == .settings_file and app.settings_file.buffer == null) continue;
            if (target != .chat) return at;
            if (app.conversation) |chat| {
                if (app.agent_chat_enabled and !chat.sessionAt(target.chat).deleted) return at;
            }
        }
    }

    /// Moves to a known destination; an unavailable direction has no effect.
    pub fn step(self: *Center, app: *shell.Shell, forward: bool) void {
        const at = self.destination(app, forward) orelse return;
        self.cursor = at;
        const target = self.entries[at];
        if (target == .keymap) return app.showKeymap();
        app.active_tab = std.meta.activeTag(target);
        app.focus_request = .center;
        switch (target) {
            .overview => {},
            .extensions => app.extensions_open = true,
            .keymap => unreachable,
            .settings_file => {},
            .chat => |id| app.conversation.?.select(id),
            .workspace => |path| {
                app.workspace_open = true;
                if (path) |p| {
                    if (app.workspace.selection == null or
                        !std.mem.eql(u8, app.workspace.selection.?, p))
                    {
                        app.workspace.open_request = p;
                        app.workspace.open_source = .tab;
                        app.workspace.preview = .loading;
                    }
                } else {
                    app.workspace.selection = null;
                    app.workspace.preview = .none;
                }
            },
        }
    }
};

pub fn stageTab(app: *shell.Shell, path: []const u8, source: PreviewSource) void {
    app.workspace.open_request = path;
    app.workspace.open_source = source;
    app.preview_position = null;
}

/// Draws the central strip and one or two real content panes; returns its focus target.
pub fn draw(app: *shell.Shell, c: *ui.Context, extent: ui.Size) ?ui.Id {
    const state = &app.center;
    const th = c.theme;
    const m = th.controls;
    const locale = app.locale;
    c.key("documents");
    const center = ui.div(c).wFull().h(0).grow(1).clip()
        .bg(th.content_background orelse th.background);
    defer center.end();
    const chat_enabled = app.agent_chat_enabled and app.conversation != null;
    const chat_visible = app.hasChatTab();
    const companion: Tab = if (chat_visible) .chat else .overview;
    const horizontal = extent.w >= 2 * pane_min_width + m.inset;
    const prefs = &app.workspace.editor_settings;
    if (!prefs.flag(.preview_tabs_enabled, null)) {
        for (state.tabs.list.items) |*item| item.preview = false;
    }
    if (app.workspace.open_request == null)
        state.tabs.trim(c.gpa, prefs, app.workspace.selection, app.workspace.drafts);
    const show_tabs = prefs.flag(.tab_bar_show, null);
    const show_buttons = prefs.flag(.tab_bar_show_tab_bar_buttons, null);
    const pinned_row = show_tabs and state.tabs.pinned != 0 and prefs.flag(.tab_bar_show_pinned_tabs_in_separate_row, null);
    const chrome_height: f32 = if (!show_tabs) 0 else tabs_height * (if (pinned_row) @as(f32, 2) else 1) + m.stroke;
    const vertical = extent.h >= chrome_height + 2 * pane_min_height + m.inset;
    const tabs_id = if (show_tabs) blk: {
        if (pinned_row) tab_strip.pinned(app, c, tabs_height);
        c.key("central-tabs");
        const tabs = ui.div(c).row().wFull().h(tabs_height).shrink(0).px(m.inset)
            .gap(m.inset).itemsCenter().bg(th.title_background orelse th.surface).clip();
        defer tabs.end();
        if (prefs.flag(.tab_bar_show_nav_history_buttons, null)) {
            if (icon(c, "go-back", locale.text(.go_back), .chevron_left, !state.canStep(app, false))) state.step(app, false);
            if (icon(c, "go-forward", locale.text(.go_forward), .chevron_right, !state.canStep(app, true))) state.step(app, true);
        }
        {
            const items = ui.div(c).row().wFull().hFull().gap(m.inset).itemsCenter().scrollX();
            defer items.end();
            if (chat_visible) {
                @import("../chat/conversation_tab_strip.zig").draw(app, c);
            } else if (!chat_enabled) {
                if (ui.tabButton(c, "companion", locale.text(.overview), app.active_tab == .overview).clicked) app.active_tab = .overview;
            }
            if (show_buttons and chat_enabled) {
                if (app.conversation.?.newMenu(c, locale, false)) app.revealConversation(c);
            }
            tab_strip.draw(app, c, if (pinned_row) state.tabs.pinned else 0, state.tabs.list.items.len);
            tab_strip.resultsTab(app, c);
            if (app.workspace_open and state.tabs.list.items.len == 0) {
                if (tab_strip.fallback(app, c)) app.hideWorkspace();
            } else if (show_buttons and app.conversation == null and !app.workspace_open) {
                if (icon(c, "open-workspace", locale.text(.open_tab), .plus, false)) app.revealWorkspace();
            }
            if (app.extensions_open) {
                if (ui.tabButton(c, "extensions", locale.text(.extensions), app.active_tab == .extensions).clicked) {
                    app.active_tab = .extensions;
                }
                if (!app.general.accessible_mode and icon(c, "close-extensions", locale.text(.ext_close_tab), .close, false))
                    app.hideExtensions();
            }
            if (app.keymap.open) {
                if (ui.tabButton(c, "keymap", locale.text(.keymap_title), app.active_tab == .keymap).clicked)
                    app.showKeymap();
                if (!app.general.accessible_mode and icon(c, "close-keymap", locale.text(.keymap_close), .close, false))
                    app.hideKeymap();
            }
            if (app.settings_file.buffer != null) app.settings_file.drawTab(app, c);
        }
        if (app.general.accessible_mode) {
            // The scrollable tab strip can hide these even when its tab is still open.
            if (app.workspace_open and icon(c, "close-workspace-accessible", locale.text(.close_tab), .close, false)) {
                if (!state.closeDocument(app, c)) app.hideWorkspace();
            }
            if (app.hasChatTab() and @import("../chat/conversation_tab_strip.zig").closeButton(app, c, app.conversation.?.active))
                app.closeConversation(c, app.conversation.?.active);
            if (app.extensions_open and icon(c, "close-extensions", locale.text(.ext_close_tab), .close, false))
                app.hideExtensions();
            if (app.keymap.open and icon(c, "close-keymap", locale.text(.keymap_close), .close, false))
                app.hideKeymap();
            if (app.settings_file.buffer != null) app.settings_file.drawClose(app, c);
        }
        if (show_buttons and state.split != null) {
            if (icon(c, "join-panes", locale.text(.join_panes), .merge_panes, false)) {
                state.split = null;
                app.focus_request = .center;
            }
        } else if (show_buttons) {
            // Moving a tab needs a second real item; no blank pane or cloned composer.
            const enabled = app.workspace_open and app.workspace.selection != null and
                (app.active_tab == companion or app.active_tab == .workspace) and !state.zoomed and !app.settingsOpen() and
                (horizontal or vertical);
            splitButton(app, c, enabled, horizontal, vertical);
        }
        const zoom_label: Message = if (state.zoomed) .restore_panes else .zoom_pane;
        const zoom_icon: ui.Icon = if (state.zoomed) .shrink_pane else .expand_pane;
        if (show_buttons and icon(c, "zoom-pane", locale.text(zoom_label), zoom_icon, false)) {
            state.zoomed = !state.zoomed;
            app.focus_request = .center;
        }
        break :blk tabs.id();
    } else 0;
    if (show_tabs) ui.divider(c) else state.split_menu = false;
    // The container and each tab keep the same IDs across split, join, and zoom.
    c.key("pane-content");
    const body = ui.div(c).wFull().h(0).grow(1).gap(m.inset).bg(th.border).clip();
    defer body.end();
    const pane_height = @max(0, extent.h - chrome_height);
    if (state.split) |split| if (chat_visible or split.moved != .chat) {
        const across = split.direction == .left or split.direction == .right;
        if (app.active_tab != .keymap and app.active_tab != .settings_file and !state.zoomed and (if (across) horizontal else vertical)) {
            if (across) _ = body.row();
            const other = if (split.moved == .workspace) companion else Tab.workspace;
            const first = if (split.direction == .left or split.direction == .up) split.moved else other;
            const second = if (first == other) split.moved else other;
            const h = if (across) pane_height else @max(0, (pane_height - m.inset) / 2);
            const first_focus = pane(app, c, first, across, true, h);
            const second_focus = pane(app, c, second, across, true, h);
            return (if (app.active_tab == first) first_focus else second_focus) orelse
                c.preferredFocusWithin(tabs_id);
        }
    };
    return pane(app, c, app.active_tab, false, false, pane_height) orelse
        c.preferredFocusWithin(tabs_id);
}

fn splitButton(app: *shell.Shell, c: *ui.Context, enabled: bool, h: bool, v: bool) void {
    const state = &app.center;
    const m = c.theme.controls;
    const was_open = state.split_menu;
    defer if (was_open or state.split_menu) {
        c.input.clearEvents();
        c.clicked = 0;
    };
    const trigger = ui.iconButton(c, "split-pane", app.locale.text(.split_pane), .split_pane, .{
        .size = toolbar_icon,
        .disabled = !enabled,
    });
    if (trigger.clicked) state.split_menu = true;
    if (!enabled) state.split_menu = false;
    const size: ui.Size = .{ .w = 220, .h = 6 * 28 + 2 * m.gap };
    const popup = ui.menu(c, "split-directions", &state.split_menu, trigger.id, size) orelse return;
    defer popup.end();
    _ = popup.panel.gap(0).scrollY();
    const prefs = &app.workspace.editor_settings;
    const locale = app.locale;
    const tr = @import("../settings/settings_content.zig").localized;
    const defaults = [_]struct { label: []const u8, direction: Direction, allowed: bool }{
        .{ .label = tr(locale, "Split vertically", "垂直拆分"), .allowed = h, .direction = if (prefs.choice(enum { left, right }, .pane_split_direction_vertical, null) == .left) .left else .right },
        .{ .label = tr(locale, "Split horizontally", "水平拆分"), .allowed = v, .direction = if (prefs.choice(enum { up, down }, .pane_split_direction_horizontal, null) == .up) .up else .down },
    };
    for (defaults, 0..) |option, i| {
        c.keyInt(i);
        const row = ui.div(c).wFull().h(28);
        defer row.end();
        if (ui.button(c, option.label, .{ .variant = .ghost, .disabled = !option.allowed }).clicked) {
            state.split = .{ .moved = app.active_tab, .direction = option.direction };
            app.focus_request = .center;
            popup.dismiss();
        }
    }
    for ([_]Direction{ .left, .right, .up, .down }) |direction| {
        const allowed = if (direction == .left or direction == .right) h else v;
        c.key(@tagName(direction));
        const row = ui.div(c).wFull().h(28);
        defer row.end();
        if (ui.button(c, app.locale.text(direction.label()), .{
            .variant = .ghost,
            .disabled = !allowed,
            .truncate = true,
        }).clicked) {
            state.split = .{ .moved = app.active_tab, .direction = direction };
            app.focus_request = .center;
            popup.dismiss();
        }
    }
}

fn pane(app: *shell.Shell, c: *ui.Context, tab: Tab, across: bool, split: bool, height: f32) ?ui.Id {
    const th = c.theme;
    const m = th.controls;
    c.key(@tagName(tab));
    const body = ui.div(c).grow(1).clip().bg(th.content_background orelse th.background);
    defer body.end();
    _ = if (across) body.w(0).hFull() else body.wFull().h(0);
    const locale = app.locale;
    const label = locale.text(switch (tab) {
        .workspace => .document_pane,
        .chat => .conversation_pane,
        .overview => .overview_pane,
        .extensions => .extensions,
        .keymap => .keymap_title,
        .settings_file => .settings_title,
    });
    c.node(body.index).name = label;
    if (split and tab != .chat) {
        const it = body.interact(.{ .name = label, .cursor = .arrow });
        if (it.focused and tab != .workspace) _ = body.border(th.focus, m.stroke);
    }
    c.node(body.index).semantic = .group;
    if (tab == .chat) {
        const files = if (app.workspace.status == .ready) app.workspace.entries else &.{};
        if (app.conversation.?.view(c, locale, .{
            .files = files,
            .commands = @import("../navigation/navigation.zig").enabled(app),
            .pane_height = height,
            .picker_blocked = app.menu.open or app.settingsOpen() or app.center.split_menu or
                app.conversation.?.sidebar_menu or app.conversation.?.central_menu or app.conversation.?.history_ui.open(),
            .providers = if (app.preferences.services) |*view| view.providers else &.{},
        })) |cmd| app.dispatchCommand(c, cmd);
    } else if (tab == .extensions) {
        _ = app.extensions.draw(c, locale);
    } else if (tab == .keymap) {
        const rect = c.rectOf(body.id());
        if (rect == null) c.changed = true;
        app.keymap.draw(c, locale, app.menu.bindings, if (rect) |r| r.h else height);
    } else if (tab == .settings_file) {
        app.settings_file.draw(app, c, height);
    } else {
        const page = ui.div(c).wFull().h(0).grow(1).gap(m.gap).clip();
        if (tab != .workspace) _ = page.p(2 * m.gap);
        defer page.end();
        if (tab == .workspace) {
            const rect = c.rectOf(page.id());
            if (rect == null) c.changed = true;
            app.workspace.document(c, locale, if (rect) |r| r.h else height);
        } else {
            const column = ui.div(c).wFull().maxW(736).py(2 * m.gap).gap(m.gap);
            defer column.end();
            ui.text(c, locale.text(.heading), .{
                .size = th.font_size * 1.5,
                .weight = .semibold,
                .wrap = true,
            });
            ui.text(c, locale.text(.welcome), .{ .color = th.muted, .wrap = true });
            if (app.conversation != null) {
                const actions = ui.div(c).wFull().itemsStart().gap(m.gap);
                defer actions.end();
                if (ui.button(c, locale.text(.open_folder), .{ .key = "launchpad-folder" }).clicked)
                    app.dispatchCommand(c, .open_folder);
                if (ui.button(c, locale.text(.open_file), .{ .key = "launchpad-file" }).clicked)
                    app.dispatchCommand(c, .open_file);
                if (ui.button(c, locale.text(.open_recent), .{ .key = "launchpad-recent" }).clicked)
                    app.dispatchCommand(c, .open_recent);
            }
        }
    }
    pane_layout.hover(app, c, body.id());
    if (split and app.focus_request == null and !app.menu.open and !app.center.split_menu and
        c.focusWithin(body.id()) and app.active_tab != tab)
    {
        app.active_tab = tab;
        c.changed = true;
    }
    pane_layout.decorate(c, body, &app.workspace.editor_settings, !split or app.active_tab == tab);
    if (tab == .workspace and !split and !app.workspace.edit_enabled and app.workspace.edit == null) return null;
    return c.preferredFocusWithin(body.id());
}

fn icon(c: *ui.Context, key: []const u8, name: []const u8, glyph: ui.Icon, disabled: bool) bool {
    return ui.iconButton(c, key, name, glyph, .{ .size = toolbar_icon, .disabled = disabled }).clicked;
}
