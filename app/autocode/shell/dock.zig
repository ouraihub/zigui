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
    const dock: ?Dock = if (!s.center.zoomed and s.terminal_open) blk: {
        const terminal = s.terminal orelse break :blk null;
        break :blk switch (terminal.prefs.dock) {
            .bottom => if (bottom_budget >= min_bottom and c.size.w >= rail_width + side_min) Dock.bottom else null,
            .left, .right => if (sides >= min_side and height >= bottom_min) terminal.prefs.dock else null,
        };
    } else null;
    if (s.terminal_frame_dock != dock) {
        const had_focus = c.focus != 0 and c.focus == s.terminal_focus;
        if (s.terminal) |terminal| {
            if (s.terminal_frame_dock != null and s.terminal_open) terminal.resetInteraction();
            if (had_focus and dock != null) terminal.focus_input = true;
        }
        if (had_focus and dock == null) s.focus_request = .center;
        s.terminal_frame_dock = dock;
    }
    s.terminal_focus = 0;

    // Reserve space for the center and the invoked terminal before other side docks.
    const terminal_side = dock == .left or dock == .right;
    const side_budget = sides - (if (terminal_side) min_side else @as(f32, 0));
    const left = !s.center.zoomed and s.left.panel.open and side_budget >= min_side;
    const right = !s.center.zoomed and s.right.open and side_budget - (if (left) min_side else @as(f32, 0)) >= min_side;
    const grips = (if (left) grip else @as(f32, 0)) + (if (right) grip else @as(f32, 0)) +
        (if (terminal_side) grip else @as(f32, 0));
    const capacity = sides - grips;
    const left_w = if (left) @min(s.left.panel.extent, capacity -
        (if (right) side_min else @as(f32, 0)) - (if (terminal_side) side_min else @as(f32, 0))) else 0;
    const right_w = if (right) @min(s.right.extent, capacity - left_w -
        (if (terminal_side) side_min else @as(f32, 0))) else 0;
    const terminal_w = if (terminal_side) terminalExtent(s, dock.?, side_min, capacity - left_w - right_w) else 0;
    const center_w = @max(0, c.size.w - rail_width - grips - left_w - right_w - terminal_w);

    const prefs = &s.workspace.editor_settings;
    const bottom_layout = prefs.choice(BottomLayout, .bottom_dock_layout, null);
    const bottom_terminal = dock == .bottom;
    const output_max = bottom_budget - (if (bottom_terminal) min_bottom else @as(f32, 0)) - grip;
    const output = !s.center.zoomed and s.bottom.open and output_max >= bottom_min;
    const output_h = if (output) @min(s.bottom.extent, output_max) else 0;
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
    if (!left or s.left.active != .conversations) if (s.conversation) |chat| {
        chat.sidebar_menu = false;
    };
    const sidebar = blk: {
        const group = ui.div(c).row().w(left_taken).h(over_left).shrink(0);
        defer group.end();
        const focus = if (left) dockPane(s, c, .left, left_w) else null;
        if (left) resize(c, @tagName(Message.resize_left), s.locale.text(.resize_left), .left, &s.left.panel.extent, side_min, capacity - right_w - terminal_w, grip);
        if (dock == .left) {
            terminalPane(s, c, terminal_w, over_left);
            resizeTerminal(s, c, .left, terminal_w, side_min, capacity - left_w - right_w, grip);
        }
        break :blk focus;
    };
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
            resize(c, @tagName(Message.resize_right), s.locale.text(.resize_right), .right, &s.right.extent, side_min, capacity - left_w - terminal_w, grip);
            _ = dockPane(s, c, .right, right_w);
        }
    }
    if (bottom_h > 0) {
        const x = if (under_left) 0 else left_taken;
        const width = center_w + (if (under_left) left_taken else 0) + (if (under_right) right_taken else 0);
        c.key("bottom-dock");
        const bottom = ui.div(c).absolute(x, top_h).size(width, bottom_h).clip();
        defer bottom.end();
        if (output) {
            resize(c, @tagName(Message.resize_bottom), s.locale.text(.resize_bottom), .bottom, &s.bottom.extent, bottom_min, bottom_budget - grip - (if (bottom_terminal) terminal_h + grip else @as(f32, 0)), grip);
            _ = dockPane(s, c, .bottom, output_h);
        }
        if (bottom_terminal) {
            resizeTerminal(s, c, .bottom, terminal_h, bottom_min, after_output - grip, grip);
            terminalPane(s, c, width, terminal_h);
        }
    }
    columns.end();
    if (sidebar) |id| pane_layout.hover(s, c, id);
    s.updateFocus(c, sidebar, focus);
    return if (rail_right) activity.draw(s, c, rail_width) else left_anchor;
}

fn terminalExtent(s: *const Shell, dock: Dock, min: f32, max: f32) f32 {
    const prefs = &s.terminal.?.prefs;
    const extent = s.terminal_extents.get(dock) orelse if (dock == .bottom) prefs.default_height else prefs.default_width;
    return @min(max, @max(min, extent));
}

fn terminalPane(s: *Shell, c: *ui.Context, width: f32, height: f32) void {
    c.key("terminal-container");
    const pane = ui.div(c).w(width).h(height).shrink(0).clip();
    defer pane.end();
    s.terminal.?.accessible_mode = s.general.accessible_mode;
    if (s.terminal.?.view(c, s.locale, height)) s.toggleTerminal(c);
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
    if (next != extent) s.terminal_extents.set(dock, next);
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
