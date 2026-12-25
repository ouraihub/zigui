//! Connects the settings log viewer to its sources and schedules visible-page refreshes.
const log_folder = @import("../../platform/windows/logging/folder.zig");
const std = @import("std");
const ui = @import("zigui_ui");
const Workbench = @import("../../workbench.zig").Workbench;
const changes = @import("settings_changes.zig");

pub const LogMemorySink = @import("../logging/log_viewer_memory.zig").Sink;

/// Borrows the startup logs directory and memory mirror until the workbench is deinitialized.
pub fn installLogViewer(self: *Workbench, folder: ?std.Io.Dir, memory: *LogMemorySink) void {
    self.shell.preferences.logs.source = .{
        .io = self.io,
        .folder = folder,
        .memory = memory,
        .recent = LogMemorySink.recent,
        .local_seconds = @import("../../platform/windows/logging/time.zig").localSeconds,
    };
}

fn logRefreshDue(active: bool, visible: bool, manual: bool, deadline: ?i96, now: i96) bool {
    return active and visible and (manual or now >= (deadline orelse now));
}

test "log refresh respects visibility and page selection even for manual requests" {
    const t = std.testing;
    try t.expect(!logRefreshDue(false, true, true, null, 0));
    try t.expect(!logRefreshDue(true, false, true, null, 0));
    try t.expect(logRefreshDue(true, true, false, null, 0));
    try t.expect(!logRefreshDue(true, true, false, 2, 1));
    try t.expect(logRefreshDue(true, true, false, 2, 2));
    try t.expect(logRefreshDue(true, true, true, 2, 1));
}

/// Processes log requests on the window currently hosting preferences.
pub fn updateLogViewer(self: *Workbench, window: *ui.platform.Window) void {
    const page = &self.shell.preferences;
    const viewer = &page.logs;
    const active = page.isShowingLogs();
    if (viewer.requested) |edit| {
        viewer.requested = null;
        if (active) switch (edit) {
            .log_visible, .log_level => changes.saveGeneral(self, edit),
            else => unreachable,
        };
    }
    if (!active or viewer.source == null) {
        self.log_refresh_at = null;
        viewer.refresh_requested = false;
        viewer.open_requested = false;
        return;
    }
    if (viewer.open_requested) {
        viewer.open_requested = false;
        viewer.notice = .none;
        if (viewer.source.?.folder) |folder| {
            log_folder.open(self.allocator, self.io, folder) catch {
                viewer.notice = .folder_failed;
            };
        }
        window.waker().wake();
    }
    if (!viewer.visible) {
        self.log_refresh_at = null;
        viewer.refresh_requested = false;
        return;
    }
    const now = std.Io.Timestamp.now(self.io, .awake).nanoseconds;
    if (logRefreshDue(active, viewer.visible, viewer.refresh_requested, self.log_refresh_at, now)) {
        viewer.refresh(self.allocator);
        self.log_refresh_at = now + 2 * std.time.ns_per_s;
        window.waker().wake();
    }
    window.requestFrameAfter(@intCast(@divFloor(self.log_refresh_at.? - now + std.time.ns_per_ms - 1, std.time.ns_per_ms)));
}
