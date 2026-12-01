//! Central navigation and pane layout. File I/O remains with the workbench host.
const std = @import("std");
const ui = @import("zigui_ui");
const shell = @import("root.zig");
const Message = @import("autocode_i18n").Message;

pub const Tab = enum { overview, workspace, chat, extensions };
const Target = union(Tab) {
    overview,
    workspace: ?[]const u8,
    chat: usize,
    extensions,

    fn eql(a: Target, b: Target) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .overview, .extensions => true,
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

    /// Releases path snapshots kept for navigation. Use the frame's long-lived allocator.
    pub fn deinit(self: *Center, gpa: std.mem.Allocator) void {
        for (self.entries[0..self.count]) |target| target.deinit(gpa);
        self.* = .{};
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

    /// Whether stepping stays within the settled navigation history.
    pub fn canStep(self: *const Center, forward: bool) bool {
        return if (forward) self.cursor + 1 < self.count else self.cursor > 0;
    }

    /// Moves to a known destination; an unavailable direction has no effect.
    pub fn step(self: *Center, app: *shell.Shell, forward: bool) void {
        if (!self.canStep(forward) or app.workspace.open_request != null) return;
        if (forward) self.cursor += 1 else self.cursor -= 1;
        const target = self.entries[self.cursor];
        app.active_tab = std.meta.activeTag(target);
        app.focus_request = .center;
        switch (target) {
            .overview => {},
            .extensions => app.extensions_open = true,
            .chat => |id| app.conversation.?.active = id,
            .workspace => |path| {
                app.workspace_open = true;
                if (path) |p| {
                    if (app.workspace.selection == null or
                        !std.mem.eql(u8, app.workspace.selection.?, p))
                    {
                        app.workspace.open_request = p;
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
    const companion: Tab = if (app.conversation != null) .chat else .overview;
    const horizontal = extent.w >= 2 * pane_min_width + m.inset;
    const vertical = extent.h >= tabs_height + 2 * pane_min_height + m.inset;
    const tabs_id = blk: {
        c.key("central-tabs");
        const tabs = ui.div(c).row().wFull().h(tabs_height).shrink(0).px(m.inset)
            .gap(m.inset).itemsCenter().bg(th.title_background orelse th.surface).clip();
        defer tabs.end();
        const back = state.canStep(false);
        const forward = state.canStep(true);
        if (icon(c, "go-back", locale.text(.go_back), .chevron_left, !back)) {
            state.step(app, false);
        }
        if (icon(c, "go-forward", locale.text(.go_forward), .chevron_right, !forward)) {
            state.step(app, true);
        }
        {
            const items = ui.div(c).row().wFull().hFull().gap(m.inset).itemsCenter().scrollX();
            defer items.end();
            const name = if (app.conversation) |chat| chat.title(c, locale) else locale.text(.overview);
            if (ui.tabButton(c, "companion", name, app.active_tab == companion).clicked) {
                app.active_tab = companion;
            }
            if (app.conversation) |chat| {
                if (chat.newMenu(c, locale, false)) {
                    app.active_tab = .chat;
                    app.focus_request = .center;
                }
            }
            if (app.workspace_open) {
                if (app.workspace.selection) |path| {
                    const name_only = std.Io.Dir.path.basename(path);
                    // Opening another file after this frame may release the selected path.
                    const label = c.alloc().dupe(u8, name_only) catch @panic("file tab label");
                    const tab = ui.workbench_controls.tabContent(
                        c,
                        "workspace",
                        label,
                        app.active_tab == .workspace,
                    );
                    defer tab.box.end();
                    app.workspace.icons.file(c, label);
                    ui.text(c, label, .{ .truncate = true });
                    if (app.workspace.edit_dirty) {
                        const dot = ui.canvas(c, .{ .width = .{ .px = 8 }, .height = .{ .px = 8 } });
                        dot.circle(.{ .x = 4, .y = 4 }, 2.5, th.muted);
                    }
                    if (tab.response.clicked) app.active_tab = .workspace;
                } else if (ui.tabButton(c, "workspace", locale.text(.workspace), app.active_tab == .workspace).clicked) {
                    app.active_tab = .workspace;
                }
                if (!app.general.accessible_mode and icon(c, "close-workspace", locale.text(.close_tab), .close, false))
                    app.hideWorkspace();
            } else if (app.conversation == null) {
                if (icon(c, "open-workspace", locale.text(.open_tab), .plus, false)) app.revealWorkspace();
            }
            if (app.extensions_open) {
                if (ui.tabButton(c, "extensions", locale.text(.extensions), app.active_tab == .extensions).clicked) {
                    app.active_tab = .extensions;
                }
                if (!app.general.accessible_mode and icon(c, "close-extensions", locale.text(.ext_close_tab), .close, false))
                    app.hideExtensions();
            }
        }
        if (app.general.accessible_mode) {
            // The scrollable tab strip can hide these even when its tab is still open.
            if (app.workspace_open and icon(c, "close-workspace", locale.text(.close_tab), .close, false))
                app.hideWorkspace();
            if (app.extensions_open and icon(c, "close-extensions", locale.text(.ext_close_tab), .close, false))
                app.hideExtensions();
        }
        if (state.split != null) {
            if (icon(c, "join-panes", locale.text(.join_panes), .merge_panes, false)) {
                state.split = null;
                app.focus_request = .center;
            }
        } else {
            // Moving a tab needs a second real item; no blank pane or cloned composer.
            const enabled = app.workspace_open and app.workspace.selection != null and
                (app.active_tab == companion or app.active_tab == .workspace) and !state.zoomed and !app.settingsOpen() and
                (horizontal or vertical);
            splitButton(app, c, enabled, horizontal, vertical);
        }
        const zoom_label: Message = if (state.zoomed) .restore_panes else .zoom_pane;
        const zoom_icon: ui.Icon = if (state.zoomed) .shrink_pane else .expand_pane;
        if (icon(c, "zoom-pane", locale.text(zoom_label), zoom_icon, false)) {
            state.zoomed = !state.zoomed;
            app.focus_request = .center;
        }
        break :blk tabs.id();
    };
    ui.divider(c);
    // The container and each tab keep the same IDs across split, join, and zoom.
    c.key("pane-content");
    const body = ui.div(c).wFull().h(0).grow(1).gap(m.inset).bg(th.border).clip();
    defer body.end();
    const pane_height = @max(0, extent.h - tabs_height - m.stroke);
    if (state.split) |split| {
        const across = split.direction == .left or split.direction == .right;
        if (!state.zoomed and (if (across) horizontal else vertical)) {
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
    }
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
    const size: ui.Size = .{ .w = 174, .h = 4 * 28 + 2 * m.gap };
    const popup = ui.menu(c, "split-directions", &state.split_menu, trigger.id, size) orelse return;
    defer popup.end();
    _ = popup.panel.gap(0).scrollY();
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
            .commands = @import("navigation.zig").enabled(app),
            .pane_height = height,
            .providers = if (app.preferences.services) |*view| view.providers else &.{},
            .picker_blocked = app.menu.open or app.settingsOpen() or app.center.split_menu or
                app.conversation.?.sidebar_menu or app.conversation.?.central_menu,
        })) |cmd| app.dispatchCommand(c, cmd);
    } else if (tab == .extensions) {
        _ = app.extensions.draw(c, locale);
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
    if (split and app.focus_request == null and !app.menu.open and !app.center.split_menu and
        c.focusWithin(body.id()) and app.active_tab != tab)
    {
        app.active_tab = tab;
        c.changed = true;
    }
    if (tab == .workspace and !split and !app.workspace.edit_enabled and app.workspace.edit == null) return null;
    return c.preferredFocusWithin(body.id());
}

fn icon(c: *ui.Context, key: []const u8, name: []const u8, glyph: ui.Icon, disabled: bool) bool {
    return ui.iconButton(c, key, name, glyph, .{ .size = toolbar_icon, .disabled = disabled }).clicked;
}
