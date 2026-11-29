//! Workbench dock geometry, activity rail, and panel rendering.
const ui = @import("zigui_ui");
const Message = @import("autocode_i18n").Message;
const central = @import("center.zig");
const Shell = @import("root.zig").Shell;

const Dock = enum {
    left,
    right,
    bottom,

    fn separator(self: Dock) Message {
        return switch (self) {
            .left => .resize_left,
            .right => .resize_right,
            .bottom => .resize_bottom,
        };
    }
};

pub const Panel = struct { open: bool = true, extent: f32 };
pub const Sidebar = enum {
    project,
    conversations,

    fn label(sidebar: Sidebar) Message {
        return switch (sidebar) {
            .project => .explorer,
            .conversations => .chat,
        };
    }

    fn icon(sidebar: Sidebar) ui.Icon {
        return switch (sidebar) {
            .project => .file,
            .conversations => .chat,
        };
    }
};
pub const LeftDock = struct {
    panel: Panel = .{ .extent = 236 },
    active: Sidebar = .project,
};

const rail_width: f32 = 42;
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
    const anchor = activityBar(s, c);
    const budget = @max(0, c.size.w - rail_width - center_min);
    const left = !s.center.zoomed and s.left.panel.open and budget >= side_min + grip;
    const right = !s.center.zoomed and s.right.open and budget >= (if (left) 2 else @as(f32, 1)) *
        (side_min + grip);
    const capacity = budget - (if (left) grip else 0) - (if (right) grip else 0);
    const left_w = if (left) @min(s.left.panel.extent, capacity -
        (if (right) side_min else @as(f32, 0))) else 0;
    const right_w = if (right) @min(s.right.extent, capacity - left_w) else 0;
    if (!left or s.left.active != .conversations) if (s.conversation) |chat| {
        chat.sidebar_menu = false;
    };
    const sidebar = if (left) dockPane(s, c, .left, left_w) else null;
    if (left) resize(s, c, .left, side_min, capacity - right_w, grip);
    {
        const center = ui.div(c).w(0).grow(1).hFull().clip();
        defer center.end();
        const max = c.size.h - caption_height - status_height - center_height_min - grip;
        const bottom = !s.center.zoomed and s.bottom.open and max >= bottom_min;
        const extent = if (bottom) @min(s.bottom.extent, max) else 0;
        const focus = central.draw(s, c, .{
            .w = @max(0, c.size.w - rail_width - left_w - right_w -
                (if (left) grip else 0) - (if (right) grip else 0)),
            .h = @max(0, c.size.h - caption_height - status_height - 2 -
                (if (bottom) extent + grip else 0)),
        });
        s.updateFocus(c, sidebar, focus);
        if (bottom) {
            resize(s, c, .bottom, bottom_min, max, grip);
            _ = dockPane(s, c, .bottom, extent);
        }
    }
    if (right) {
        resize(s, c, .right, side_min, capacity - left_w, grip);
        _ = dockPane(s, c, .right, right_w);
    }
    return anchor;
}

fn activityBar(s: *Shell, c: *ui.Context) ui.Id {
    const th = c.theme;
    const rail = ui.div(c).w(rail_width).hFull().shrink(0).py(th.controls.inset)
        .gap(2 * th.controls.inset).itemsCenter().clip().bg(th.title_background orelse th.surface);
    defer rail.end();
    sidebarButton(s, c, .project);
    if (s.conversation != null) {
        sidebarButton(s, c, .conversations);
    } else {
        if (ui.iconButton(c, "right", s.locale.text(.chat), .chat, .{
            .selected = s.right.open,
        }).clicked) s.right.open = !s.right.open;
        if (ui.iconButton(c, "bottom", s.locale.text(.output), .terminal, .{
            .selected = s.bottom.open,
        }).clicked) s.toggleTerminal(c);
    }
    ui.spacer(c);
    const manage = ui.iconButton(c, "manage", s.locale.text(.manage), .gear, .{
        .size = rail_width - 8,
        .disabled = s.menu.open or s.center.split_menu or s.settingsOpen(),
        .svg = if (s.activity_icons) |cache| .{
            .cache = cache,
            .source = @embedFile("activity_icons/activity_settings.svg"),
        } else null,
    });
    if (manage.clicked) s.settings_menu.open = true;
    return manage.id;
}

fn sidebarButton(s: *Shell, c: *ui.Context, sidebar: Sidebar) void {
    const selected = !s.center.zoomed and s.left.panel.open and s.left.active == sidebar;
    if (ui.iconButton(c, @tagName(sidebar), s.locale.text(sidebar.label()), sidebar.icon(), .{
        .size = rail_width - 8,
        .selected = selected,
        .svg = if (s.activity_icons) |cache| .{ .cache = cache, .source = switch (sidebar) {
            .project => @embedFile("activity_icons/activity_explorer.svg"),
            .conversations => @embedFile("activity_icons/tabler_cat.svg"),
        } } else null,
    }).clicked) s.toggleSidebar(sidebar);
}

fn resize(s: *Shell, c: *ui.Context, dock: Dock, min: f32, max: f32, grip: f32) void {
    const panel: *Panel = switch (dock) {
        .left => &s.left.panel,
        .right => &s.right,
        .bottom => &s.bottom,
    };
    ui.splitter(c, @tagName(dock.separator()), s.locale.text(dock.separator()), &panel.extent, .{
        .axis = if (dock == .bottom) .y else .x,
        .sign = if (dock == .left) 1 else -1,
        .min = min,
        .max = max,
        .grip = grip,
    });
}

fn dockPane(s: *Shell, c: *ui.Context, dock: Dock, extent: f32) ?ui.Id {
    if (dock == .left and s.left.active == .conversations) if (s.conversation) |chat| {
        c.key("conversations-panel");
        const pane = ui.div(c).w(extent).hFull().p(c.theme.controls.gap).shrink(0)
            .clip().bg(c.theme.panel_background orelse c.theme.surface);
        defer pane.end();
        if (chat.sidebar(c, s.locale)) {
            s.revealConversation(c);
        }
        if (chat.open_services) {
            chat.open_services = false;
            s.preferences.show(.services);
        }
        return pane.id();
    };
    if (dock == .bottom) if (s.terminal) |terminal| {
        if (terminal.view(c, s.locale, extent)) {
            s.bottom.open = false;
            c.changed = true;
        }
        return null;
    };
    c.keyInt(@backingInt(dock));
    const m = c.theme.controls;
    const b = ui.div(c).p(m.gap).gap(m.inset).clip().shrink(0)
        .bg(if (dock == .bottom) c.theme.content_background orelse c.theme.background else c.theme.panel_background orelse c.theme.surface);
    defer b.end();
    _ = if (dock == .bottom) b.wFull().h(extent) else b.w(extent).hFull();
    c.node(b.index).semantic = .group;
    const heading: Message = switch (dock) {
        .left => .files,
        .right => .session,
        .bottom => .workspace_output,
    };
    c.node(b.index).name = s.locale.text(heading);
    if (dock == .left) {
        // Empty/loading trees still need a visible, named focus target.
        c.node(b.index).focusable = true;
        if (c.focus == b.id()) _ = b.border(c.theme.focus, m.focus_width);
    }
    const label = ui.div(c).wFull().h(c.theme.font_size * 1.5).shrink(0);
    ui.text(c, s.locale.text(heading), .{ .weight = .semibold, .truncate = true });
    const text = c.node(label.index).first_child;
    c.node(text).name = null;
    label.end();
    if (dock != .left) {
        ui.text(c, s.locale.text(if (dock == .right) .chat_unavailable else .terminal_unavailable), .{
            .color = c.theme.muted,
            .wrap = true,
        });
        return null;
    }
    if (s.workspace.watch_failed)
        ui.text(c, s.locale.text(.watch_failed), .{ .color = c.theme.muted, .truncate = true });
    const headings: f32 = if (s.workspace.watch_failed) 2 else 1;
    s.workspace.tree(c, s.locale, availableHeight(c, b, 2 * m.gap, headings));
    return b.id();
}

fn availableHeight(c: *ui.Context, box: ui.Div, padding: f32, headings: f32) f32 {
    const rect = c.rectOf(box.id()) orelse {
        c.changed = true;
        return 0;
    };
    return @max(0, rect.h - padding - headings * (1.5 * c.theme.font_size + c.theme.controls.gap));
}
