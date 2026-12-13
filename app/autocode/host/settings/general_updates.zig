//! Projects the background release check into the settings window.
const std = @import("std");
const Workbench = @import("../../workbench.zig").Workbench;

pub fn refresh(app: *Workbench) void {
    const checker = if (app.updates) |*value| value else return;
    const previous = std.meta.activeTag(checker.status);
    if (app.config.general.auto_update) {
        if (checker.status == .idle) checker.start(app.window.waker());
    } else if (checker.status != .idle) {
        checker.cancel();
    }
    const changed = checker.poll();
    const zh = app.shell.locale == .zh_cn;
    app.shell.preferences.update_status = switch (checker.status) {
        .idle => null,
        .checking => if (zh) "正在检查更新…" else "Checking for updates…",
        .unavailable => if (zh) "暂时无法检查更新。" else "Could not check for updates.",
        .no_published_release => if (zh) "官方尚未发布版本。" else "No official release has been published.",
        .up_to_date => if (zh) "当前版本已是最新。" else "You’re up to date.",
        .update_available => |*version| if (zh)
            std.fmt.bufPrint(&app.update_text, "有新版本：{s}", .{version.slice()}) catch unreachable
        else
            std.fmt.bufPrint(&app.update_text, "Update available: {s}", .{version.slice()}) catch unreachable,
    };
    if (changed or previous != std.meta.activeTag(checker.status)) {
        if (app.settings_window) |window| if (!window.closed) window.waker().wake();
    }
}
