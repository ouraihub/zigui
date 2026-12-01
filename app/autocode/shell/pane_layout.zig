//! Pane presentation and debounced focus; overlays never receive input.
const std = @import("std");
const ui = @import("zigui_ui");
const E = @import("autocode_settings_contract").editor;
const Shell = @import("root.zig").Shell;

pub fn insets(prefs: *const E.Settings, centered: bool, zoomed: bool, width: f32) ui.Edges {
    if (zoomed) return .all(if (prefs.flag(.zoomed_padding, null)) 8 else 0);
    if (!centered) return .{};
    const left = prefs.number(.centered_layout_left_padding, null) * width;
    const right = prefs.number(.centered_layout_right_padding, null) * width;
    const scale = if (left + right > 0) @min(1, @max(0, width - 180) / (left + right)) else 0;
    return .{ .left = left * scale, .right = right * scale };
}

pub fn decorate(c: *ui.Context, pane: ui.Div, prefs: *const E.Settings, active: bool) void {
    const opacity = prefs.number(.active_pane_modifiers_inactive_opacity, null);
    const border = prefs.number(.active_pane_modifiers_border_size, null);
    if ((active or opacity >= 1) and (!active or border <= 0)) return;
    const rect = c.rectOf(pane.id()) orelse {
        c.changed = true;
        return;
    };
    c.key("pane-treatment");
    const surface = ui.div(c).absolute(0, 0).size(rect.w, rect.h);
    if (active) _ = surface.border(c.theme.accent, border) else _ = surface.bg((c.theme.content_background orelse c.theme.background).withAlpha(1 - opacity));
    surface.end();
}

pub fn hover(app: *const Shell, c: *ui.Context, root: ui.Id) void {
    const prefs = &app.workspace.editor_settings;
    if (!prefs.flag(.focus_follows_mouse_enabled, null)) return;
    const Tracker = struct { since: ?u64 = null };
    const tracker = c.useState(Tracker, root ^ 0x3a1d_79bb_e588_19df);
    const rect = c.rectOf(root) orelse return;
    if (!rect.contains(c.input.pointer) or !c.window_active or c.input.pointer_down or
        c.input.preedit != null or c.input.ime_commit != null or app.settingsOpen() or
        app.menu.open or app.center.split_menu or app.debugger.open or app.focus_request != null or c.focusWithin(root))
    {
        tracker.since = null;
        return;
    }
    if (tracker.since == null) tracker.since = c.time_ms;
    const delay: u64 = @intFromFloat(prefs.number(.focus_follows_mouse_debounce_ms, null));
    const remaining = delay -| (c.time_ms -| tracker.since.?);
    if (remaining == 0) {
        if (c.preferredFocusWithin(root)) |id| c.setFocus(id);
    } else {
        const wake: u32 = @intCast(@min(remaining, std.math.maxInt(u32)));
        c.frame_after_ms = @min(c.frame_after_ms orelse wake, wake);
    }
}
