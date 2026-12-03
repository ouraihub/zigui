//! Workbench dock geometry and panel rendering.
const ui = @import("zigui_ui");
const Message = @import("autocode_i18n").Message;
const central = @import("center.zig");
const Shell = @import("root.zig").Shell;
const activity = @import("activity_bar.zig");
const pane_layout = @import("pane_layout.zig");
const BottomLayout = enum { contained, full, left_aligned, right_aligned };

const Terminal = @import("autocode_settings_contract").Terminal;
const Dock = Terminal.Dock;

pub const Panel = struct { open: bool = true, extent: f32 };
const panels = @import("panel_dock.zig");
pub const Sidebar = panels.Kind;
pub const LeftDock = struct {
    panel: Panel = .{ .extent = 240 },
    active: Sidebar = .project,
};

const center_min: f32 = 240;
const side_min: f32 = 112;
const bottom_min: f32 = 108;
const center_height_min: f32 = 215;
pub const caption_height: f32 = 29;
pub const status_height: f32 = 26;

/// Draws the workbench body and returns the management menu anchor.
pub fn drawBody(s: *Shell, c: *ui.Context) ui.Id {
    const grip = c.theme.controls.inset;
    const body = ui.div(c).row().wFull().h(0).grow(1).clip().bg(c.theme.background);
    defer body.end();
    const rail_width = activity.width(s, c);
    const rail_right = activity.onRight(s);
    const left_anchor = if (!rail_right) activity.draw(s, c, rail_width) else 0;
    const height = @max(0, c.size.h - caption_height - status_height - 2 * c.theme.controls.stroke);
    const min_side = side_min + grip;
    const sides = @max(0, c.size.w - rail_width - center_min);
    const bottom_budget = height - center_height_min;
    const min_bottom = bottom_min + grip;
    const side = s.left.active;
    const position = panels.position(s, side);
    const open = !s.center.zoomed and s.left.panel.open;
    const debugger_terminal = open and side == .debugger and position != .bottom and
        s.terminal_open and s.terminal != null and s.terminal.?.prefs.dock == .bottom and
        sides >= min_side and height >= 2 * bottom_min + 90;
    const dock: ?Dock = if (!s.center.zoomed and s.terminal_open) blk: {
        const terminal = s.terminal orelse break :blk null;
        break :blk switch (terminal.prefs.dock) {
            .bottom => if (debugger_terminal or (bottom_budget >= min_bottom and c.size.w >= rail_width + side_min)) Dock.bottom else null,
            .left, .right => if (sides >= min_side and height >= bottom_min) terminal.prefs.dock else null,
        };
    } else null;
    if (s.terminal_frame_dock != dock or s.terminal_below_debugger != debugger_terminal) {
        const had_focus = c.focus != 0 and c.focus == s.terminal_focus;
        if (s.terminal) |terminal| {
            if (s.terminal_frame_dock != null and s.terminal_open) terminal.resetInteraction();
            if (had_focus and dock != null) terminal.focus_input = true;
        }
        if (had_focus and dock == null) s.focus_request = .center;
        s.terminal_frame_dock = dock;
        s.terminal_below_debugger = debugger_terminal;
    }
    s.debugger.build_in_terminal = open and side == .debugger and dock != null and s.debugger.show_build;
    s.terminal_focus = 0;

    // Reserve space for the center and the invoked terminal before other side docks.
    const terminal_side = dock == .left or dock == .right;
    const side_budget = sides - (if (terminal_side) min_side else @as(f32, 0));
    const left = open and position == .left and side_budget >= min_side;
    const panel_right = open and position == .right and side_budget >= min_side;
    const right = panel_right or (!s.center.zoomed and s.right.open and
        side_budget - (if (left) min_side else @as(f32, 0)) >= min_side);
    const grips = (if (left) grip else @as(f32, 0)) + (if (right) grip else @as(f32, 0)) +
        (if (terminal_side) grip else @as(f32, 0));
    const capacity = sides - grips;
    const panel_extent = panels.extent(s, side);
    const left_w = if (left) @min(panel_extent, capacity -
        (if (right) side_min else @as(f32, 0)) - (if (terminal_side) side_min else @as(f32, 0))) else 0;
    const right_w = if (right) @min(if (panel_right) panel_extent else s.right.extent, capacity - left_w -
        (if (terminal_side) side_min else @as(f32, 0))) else 0;
    const terminal_w = if (terminal_side) terminalExtent(s, dock.?, side_min, capacity - left_w - right_w) else 0;
    const center_w = @max(0, c.size.w - rail_width - grips - left_w - right_w - terminal_w);

    const prefs = &s.workspace.editor_settings;
    const bottom_layout = prefs.choice(BottomLayout, .bottom_dock_layout, null);
    const bottom_terminal = dock == .bottom and !debugger_terminal;
    const output_max = bottom_budget - (if (bottom_terminal) min_bottom else @as(f32, 0)) - grip;
    const panel_bottom = open and position == .bottom and output_max >= bottom_min;
    const output = panel_bottom or (!s.center.zoomed and s.bottom.open and output_max >= bottom_min);
    const output_h = if (output) @min(if (panel_bottom) panel_extent else s.bottom.extent, output_max) else 0;
    const after_output = bottom_budget - (if (output) output_h + grip else @as(f32, 0));
    const terminal_h = if (bottom_terminal) terminalExtent(s, .bottom, bottom_min, after_output - grip) else 0;
    const bottom_h = output_h + terminal_h + (if (output) grip else @as(f32, 0)) + (if (bottom_terminal) grip else @as(f32, 0));
    const top_h = @max(0, height - bottom_h);
    const under_left = bottom_layout == .full or bottom_layout == .left_aligned;
    const under_right = bottom_layout == .full or bottom_layout == .right_aligned;
    const over_left = if (under_left) top_h else height;
    const over_right = if (under_right) top_h else height;
    const left_taken = (if (left) left_w + grip else @as(f32, 0)) + (if (dock == .left) terminal_w + grip else @as(f32, 0));
    const right_taken = (if (right) right_w + grip else @as(f32, 0)) + (if (dock == .right) terminal_w + grip else @as(f32, 0));
    c.key("dock-columns");
    const columns = ui.div(c).row().w(0).grow(1).hFull().itemsStart().clip();
    if ((!left and !panel_right) or s.left.active != .conversations) if (s.conversation) |chat| {
        chat.sidebar_menu = false;
        chat.history_ui.dismiss();
    };
    var sidebar: ?ui.Id = null;
    {
        const group = ui.div(c).row().w(left_taken).h(over_left).shrink(0);
        defer group.end();
        if (left) {
            sidebar = if (debugger_terminal)
                debuggerColumn(s, c, .left, left_w, over_left, grip)
            else
                sidePane(s, c, side, .left, left_w, over_left);
            resizePanel(s, c, side, .left, left_w, side_min, capacity - right_w - terminal_w, grip);
        }
        if (dock == .left) {
            terminalPane(s, c, terminal_w, over_left);
            resizeTerminal(s, c, .left, terminal_w, side_min, capacity - left_w - right_w, grip);
        }
    }
    const focus = blk: {
        const padding = pane_layout.insets(prefs, s.centered_layout, s.center.zoomed, center_w);
        c.key("central-dock");
        const box = ui.div(c).w(0).grow(1).h(top_h).clip();
        defer box.end();
        c.node(box.index).style.padding = padding;
        break :blk central.draw(s, c, .{ .w = @max(0, center_w - padding.horizontal()), .h = @max(0, top_h - padding.vertical()) });
    };
    {
        const group = ui.div(c).row().w(right_taken).h(over_right).shrink(0);
        defer group.end();
        if (dock == .right) {
            resizeTerminal(s, c, .right, terminal_w, side_min, capacity - left_w - right_w, grip);
            terminalPane(s, c, terminal_w, over_right);
        }
        if (right) {
            if (panel_right) {
                resizePanel(s, c, side, .right, right_w, side_min, capacity - left_w - terminal_w, grip);
                sidebar = if (debugger_terminal)
                    debuggerColumn(s, c, .right, right_w, over_right, grip)
                else
                    sidePane(s, c, side, .right, right_w, over_right);
            } else {
                resize(c, @tagName(Message.resize_right), s.locale.text(.resize_right), .right, &s.right.extent, side_min, capacity - left_w - terminal_w, grip);
                dockPane(s, c, .right, right_w);
            }
        }
    }
    if (bottom_h > 0) {
        const x = if (under_left) 0 else left_taken;
        const width = center_w + (if (under_left) left_taken else 0) + (if (under_right) right_taken else 0);
        c.key("bottom-dock");
        const bottom = ui.div(c).absolute(x, top_h).size(width, bottom_h).clip();
        defer bottom.end();
        if (output) {
            const max = bottom_budget - grip - (if (bottom_terminal) terminal_h + grip else @as(f32, 0));
            if (panel_bottom) {
                resizePanel(s, c, side, .bottom, output_h, bottom_min, max, grip);
                sidebar = sidePane(s, c, side, .bottom, output_h, output_h);
            } else {
                resize(c, @tagName(Message.resize_bottom), s.locale.text(.resize_bottom), .bottom, &s.bottom.extent, bottom_min, max, grip);
                dockPane(s, c, .bottom, output_h);
            }
        }
        if (bottom_terminal) {
            resizeTerminal(s, c, .bottom, terminal_h, bottom_min, after_output - grip, grip);
            terminalPane(s, c, width, terminal_h);
        }
    }
    columns.end();
    if (sidebar) |id| pane_layout.hover(s, c, id);
    panels.updateFocus(s, c, sidebar, focus);
    return if (rail_right) activity.draw(s, c, rail_width) else left_anchor;
}

fn debuggerColumn(s: *Shell, c: *ui.Context, dock: Dock, width: f32, height: f32, grip: f32) ui.Id {
    const column = ui.div(c).w(width).h(height).shrink(0).clip();
    defer column.end();
    const max = height - grip - 145;
    const terminal_h = terminalExtent(s, .bottom, bottom_min, max);
    const panel = sidePane(s, c, .debugger, dock, width, height - terminal_h - grip);
    resizeTerminal(s, c, .bottom, terminal_h, bottom_min, max, grip);
    terminalPane(s, c, width, terminal_h);
    return panel;
}

fn terminalExtent(s: *const Shell, dock: Dock, min: f32, max: f32) f32 {
    const prefs = &s.terminal.?.prefs;
    const initial = if (dock == .bottom) prefs.default_height else prefs.default_width;
    const flexible = dock != .bottom and s.workspace.editor_settings.flag(.terminal_flexible, null);
    const extent = if (s.terminal_extents.get(dock)) |value|
        (if (flexible) value * max else value)
    else initial;
    return @min(max, @max(min, extent));
}

fn terminalPane(s: *Shell, c: *ui.Context, width: f32, height: f32) void {
    c.key("terminal-container");
    const pane = ui.div(c).w(width).h(height).shrink(0).clip();
    defer pane.end();
    if (s.debugger.build_in_terminal) if (s.debugger.build_output) |output| {
        const tr = @import("settings_content.zig").localized;
        const bar = ui.div(c).row().wFull().h(30).px(c.theme.controls.inset).itemsCenter().bg(c.theme.title_background orelse c.theme.surface);
        ui.text(c, tr(s.locale, "Terminal · Build", "终端 · 构建"), .{ .truncate = true });
        ui.spacer(c);
        if (ui.iconButton(c, "debugger-build-shell", s.locale.text(.terminal), .terminal, .{ .size = 23 }).clicked) {
            s.debugger.show_build = false;
            if (s.terminal.?.status == .idle) s.terminal.?.status = .starting;
            s.terminal.?.focus_input = true;
        }
        if (ui.iconButton(c, "debugger-build-hide", s.locale.text(.close_terminal), .close, .{ .size = 23 }).clicked) s.toggleTerminal(c);
        bar.end();
        ui.divider(c);
        const body = ui.div(c).wFull().h(0).grow(1).p(5).scrollYFollowEnd(false).clip().bg(c.theme.content_background orelse c.theme.background);
        defer body.end();
        s.debugger.drawBuildOutput(c, s.locale, output);
        return;
    };
    s.terminal.?.accessible_mode = s.general.accessible_mode;
    if (s.terminal.?.view(c, s.locale, height, &s.terminal_tabs)) s.toggleTerminal(c);
    if (c.focusWithin(pane.id())) s.terminal_focus = c.focus;
    pane_layout.hover(s, c, pane.id());
}

fn resizeTerminal(s: *Shell, c: *ui.Context, dock: Dock, extent: f32, min: f32, max: f32, grip: f32) void {
    const name: []const u8 = switch (s.locale) {
        .en => switch (dock) {
            .left => "Resize left terminal",
            .right => "Resize right terminal",
            .bottom => "Resize bottom terminal",
        },
        .zh_cn => switch (dock) {
            .left => "调整左侧终端",
            .right => "调整右侧终端",
            .bottom => "调整底部终端",
        },
    };
    var next = extent;
    resize(c, @tagName(dock), name, dock, &next, min, max, grip);
    if (next != extent) {
        const flexible = dock != .bottom and s.workspace.editor_settings.flag(.terminal_flexible, null);
        s.terminal_extents.set(dock, if (flexible) next / max else next);
    }
}
fn resize(c: *ui.Context, key: []const u8, label: []const u8, dock: Dock, extent: *f32, min: f32, max: f32, grip: f32) void {
    ui.splitter(c, key, label, extent, .{
        .axis = if (dock == .bottom) .y else .x,
        .sign = if (dock == .left) 1 else -1,
        .min = min,
        .max = max,
        .grip = grip,
    });
}

fn sidePane(s: *Shell, c: *ui.Context, kind: Sidebar, dock: Dock, extent: f32, pane_height: f32) ui.Id {
    if (kind == .conversations) if (s.conversation) |chat| {
        c.key("conversations-panel");
        const pane = ui.div(c).w(extent).hFull().p(c.theme.controls.gap).shrink(0)
            .clip().bg(c.theme.panel_background orelse c.theme.surface);
        defer pane.end();
        if (chat.sidebar(c, s.locale)) {
            s.revealConversation(c);
        }
        if (chat.history_ui.open() and (chat.sidebar_menu or chat.central_menu or chat.model_popup.open or s.settingsOpen() or s.menu.open)) chat.history_ui.dismiss();
        if (!chat.sidebar_menu and !chat.central_menu and !chat.model_popup.open and !s.settingsOpen() and !s.menu.open) {
            if (chat.history_ui.draw(chat, c, s.locale)) s.revealConversation(c);
            if (chat.history_ui.delete_request) |index| {
                chat.history_ui.delete_request = null;
                s.closeConversation(c, index);
                chat.delete(index);
                s.focus_request = .sidebar;
            }
        }
        if (chat.open_services) {
            chat.open_services = false;
            s.preferences.show(.services);
        }
        return pane.id();
    };
    c.key(@tagName(kind));
    const m = c.theme.controls;
    const b = ui.div(c).p(m.gap).gap(m.inset).clip().shrink(0)
        .bg(if (dock == .bottom) c.theme.content_background orelse c.theme.background else c.theme.panel_background orelse c.theme.surface);
    defer b.end();
    _ = if (dock == .bottom) b.wFull().h(extent) else b.w(extent).h(pane_height);
    c.node(b.index).semantic = .group;
    const heading: Message = switch (kind) {
        .project => .files,
        .conversations => .chat,
        .search => .search_panel,
        .outline => .outline_panel,
        .git => .git_panel,
        .debugger => .debugger_panel,
    };
    c.node(b.index).name = s.locale.text(heading);
    c.node(b.index).focusable = true;
    if (c.focus == b.id()) _ = b.border(c.theme.focus, m.focus_width);
    if (kind == .git) {
        @import("git_dock.zig").draw(s, c, @max(0, pane_height - 2 * m.gap));
        return b.id();
    }
    if (kind == .debugger) {
        _ = b.p(0).gap(0);
        s.debugger.icons = s.activity_icons;
        switch (s.debugger.drawDock(c, s.locale, pane_height, dock == .bottom, s.terminalOpen())) {
            .none => {},
            .reveal_terminal => if (s.terminal != null and !s.terminal_open) {
                s.terminal_open = true;
                c.changed = true;
            },
            .terminal => s.toggleTerminal(c),
        }
        return b.id();
    }
    const label = ui.div(c).row().wFull().h(c.theme.font_size * 1.5).itemsCenter().gap(m.gap).shrink(0);
    const heading_box = ui.div(c).w(0).grow(1).clip();
    ui.text(c, s.locale.text(heading), .{ .weight = .semibold, .truncate = true });
    c.node(c.node(heading_box.index).first_child).name = null;
    heading_box.end();
    if (kind == .project and (s.security.mode == .trusted or s.security.mode == .blanket)) {
        if (ui.iconButton(c, "project-new-file", if (s.locale == .en) "New File" else "新建文件", .plus, .{ .size = c.theme.font_size * 1.5 }).clicked) s.showPathDialog(.create_file);
    }
    label.end();
    if (kind == .project and s.workspace.watch_failed)
        ui.text(c, s.locale.text(.watch_failed), .{ .color = c.theme.muted, .truncate = true });
    const headings: f32 = if (kind == .project and s.workspace.watch_failed) 2 else 1;
    const height = @max(0, pane_height - 2 * m.gap - headings * (1.5 * c.theme.font_size + m.gap));
    switch (kind) {
        .project => {
            s.workspace.tree_state.actions.enabled = s.security.mode == .trusted or s.security.mode == .blanket;
            s.workspace.tree_state.drop_pane = b.id();
            s.workspace.tree(c, s.locale, height);
        },
        .conversations => {},
        .search => if (s.panel_search.drawDock(c, s.locale, &s.workspace, height)) |selection| {
            if (selection == .hit) s.panel_search.picked_hit = selection.hit;
        },
        .outline => if (s.workspace_open and s.active_tab == .workspace)
            @import("outline_panel.zig").draw(c, s.locale, &s.workspace, height, if (s.git_panel) |*result| result else null)
        else
            ui.text(c, s.locale.text(.select_file), .{ .color = c.theme.muted, .wrap = true }),
        .git, .debugger => unreachable,
    }
    return b.id();
}

fn resizePanel(s: *Shell, c: *ui.Context, kind: Sidebar, dock: Dock, extent: f32, min: f32, max: f32, grip: f32) void {
    const label: Message = switch (dock) { .left => .resize_left, .right => .resize_right, .bottom => .resize_bottom };
    var next = extent;
    resize(c, @tagName(label), s.locale.text(label), dock, &next, min, max, grip);
    if (next != extent) panels.resize(s, kind, next);
}

fn dockPane(s: *Shell, c: *ui.Context, dock: Dock, extent: f32) void {
    c.keyInt(@backingInt(dock));
    const pane = ui.div(c).p(c.theme.controls.gap).clip().shrink(0).bg(c.theme.surface);
    defer pane.end();
    _ = if (dock == .bottom) pane.wFull().h(extent) else pane.w(extent).hFull();
    c.node(pane.index).semantic = .group;
    c.node(pane.index).name = s.locale.text(if (dock == .bottom) .workspace_output else .session);
    ui.text(c, s.locale.text(if (dock == .bottom) .terminal_unavailable else .chat_unavailable), .{ .wrap = true });
}
