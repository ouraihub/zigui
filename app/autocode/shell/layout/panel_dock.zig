//! Side-panel selection and preferences, shared by dock geometry and commands.
const std = @import("std");
const ui = @import("zigui_ui");
const settings = @import("autocode_settings_contract");
const Shell = @import("../root.zig").Shell;
const E = settings.editor;
const Dock = settings.Terminal.Dock;

pub const Kind = enum { project, conversations, search, outline, git, debugger };

pub const State = struct {
    widths: std.EnumArray(Kind, ?f32) = .initFill(null),
    focus_toggle: ?Kind = null,
};

pub fn position(s: *const Shell, kind: Kind) Dock {
    const prefs = &s.workspace.editor_settings;
    const id: E.Id = switch (kind) {
        .conversations => if (prefs.choice(E.agent_chat.Dock, .agent_chat_dock, null) == .right) return .right else return .left,
        .project => .project_panel_dock,
        .search => .search_panel_dock,
        .outline => .outline_panel_dock,
        .git => .git_panel_dock,
        .debugger => .debugger_dock,
    };
    return switch (prefs.choice(enum { left, right, bottom }, id, null)) {
        .left => .left,
        .right => .right,
        .bottom => .bottom,
    };
}

pub fn extent(s: *const Shell, kind: Kind) f32 {
    const id: E.Id = switch (kind) {
        .project, .conversations => return s.left.panel.extent,
        .search => .search_panel_default_width,
        .outline => .outline_panel_default_width,
        .git => .git_panel_default_width,
        .debugger => return s.panels.widths.get(kind) orelse 300,
    };
    return s.panels.widths.get(kind) orelse s.workspace.editor_settings.number(id, null);
}

pub fn resize(s: *Shell, kind: Kind, value: f32) void {
    switch (kind) {
        .project, .conversations => s.left.panel.extent = value,
        else => s.panels.widths.set(kind, value),
    }
}

pub fn show(s: *Shell, kind: Kind) void {
    s.left.active = kind;
    s.left.panel.open = true;
    s.debugger.open = kind == .debugger;
    s.focus_request = .sidebar;
}

pub fn close(s: *Shell) void {
    s.left.panel.open = false;
    s.debugger.open = false;
    s.focus_request = .center;
}

pub fn selected(s: *const Shell, kind: Kind) bool {
    return !s.center.zoomed and s.left.panel.open and s.left.active == kind;
}

pub fn searchVisible(s: *const Shell) bool {
    return s.left.panel.open and s.left.active == .search;
}

pub fn updateFocus(s: *Shell, c: *ui.Context, sidebar: ?ui.Id, center: ?ui.Id) void {
    if (s.panels.focus_toggle) |kind| {
        s.panels.focus_toggle = null;
        if (selected(s, kind) and sidebar != null and c.focusWithin(sidebar.?)) {
            if (s.workspace.editor_settings.flag(.close_panel_on_toggle, null)) close(s);
            s.focus_request = .center;
        } else {
            s.center.zoomed = false;
            show(s, kind);
            c.changed = true;
            return;
        }
        c.changed = true;
    }
    if (s.focus_request) |destination| {
        s.focus_request = null;
        const target = if (destination == .sidebar and sidebar != null)
            c.preferredFocusWithin(sidebar.?) orelse center
        else
            center;
        c.setFocus(target orelse 0);
    }
}
