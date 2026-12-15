//! Hidden workbench checks and the menu paths shared with PNG captures.
const std = @import("std");
const ui = @import("zigui_ui");
const settings = @import("autocode_settings");
const Workbench = @import("../workbench.zig").Workbench;
const settings_window = @import("../host/settings/settings_window.zig");
const settings_log_viewer = @import("../host/settings/settings_log_viewer.zig");
const settings_projection = @import("../host/settings/settings_projection.zig");
const settings_changes = @import("../host/settings/settings_changes.zig");
const Options = @import("startup_cli.zig").Options;
// Start from the first workbench frame. A capture stops at the selected view.
pub fn exerciseWorkbench(app: *Workbench, options: Options, original_theme: ui.Theme) !void {
    const window = app.window;
    if (options.capture == null) try checkSettingsWindow(app);
    if (window.pixmap == null) return error.WorkbenchFrameMissing;
    if (window.ctx.regions.items.len != 1) return error.WorkbenchFrameMissing;
    var vertical = false;
    for (window.ctx.hits.items) |hit| vertical = vertical or hit.cursor == .resize_ew;
    if (!vertical) return error.WorkbenchSplitterMissing;
    if (options.capture == null) try checkTerminal(app);
    window.ctx.input.pushKey(.{ .key = .f10 });
    window.frame();
    if (!app.shell.menu.open or window.ctx.focus == 0) return error.WorkbenchMenuMissing;
    if (options.capture_view == .file_menu) {
        window.ctx.input.pushKey(.{ .key = .right });
        window.frame();
    }
    if (options.capture != null and options.capture_view == .workbench) {
        window.ctx.input.pushKey(.{ .key = .escape });
        window.frame();
        if (app.shell.menu.open) return error.WorkbenchMenuStillOpen;
    }
    if (options.capture_view == .theme or options.capture == null) {
        for (0..2) |_| {
            window.ctx.input.pushKey(.{ .key = .down });
            window.frame();
        }
        window.ctx.input.pushKey(.{ .key = .enter });
        window.frame();
        if (app.shell.menu.open or !app.shell.theme_picker.open) {
            return error.ThemePickerMissing;
        }
        if (options.capture == null) {
            window.ctx.input.pushText(settings.light_theme_name);
            window.frame();
            const light = app.config.projectNamedTheme(settings.light_theme_name).?;
            if (!app.shell.theme_picker.open or
                !std.meta.eql(window.ctx.theme, light.theme)) return error.ThemePreviewFailed;
            window.ctx.input.pushKey(.{ .key = .escape });
            window.frame();
            if (app.shell.theme_picker.open or
                !std.meta.eql(window.ctx.theme, original_theme)) return error.ThemeRevertFailed;
            window.ctx.input.pushKey(.{ .key = .f10 });
            window.frame();
            for (0..2) |_| {
                window.ctx.input.pushKey(.{ .key = .down });
                window.frame();
            }
            window.ctx.input.pushKey(.{ .key = .enter });
            window.frame();
            window.ctx.input.pushText(settings.light_theme_name);
            window.frame();
            window.ctx.input.pushKey(.{ .key = .enter });
            window.frame();
            if (app.shell.theme_picker.open or app.shell.theme_picker.choice != .named or
                !std.mem.eql(u8, app.shell.theme_picker.choice.named, settings.light_theme_name) or
                !std.meta.eql(window.ctx.theme, light.theme)) return error.ThemeSwitchFailed;
        }
    }
    if (options.capture_view == .keymap) {
        window.ctx.input.pushKey(.{ .key = .down });
        window.frame();
        window.ctx.input.pushKey(.{ .key = .enter });
        window.frame();
        if (app.shell.menu.open or app.shell.active_tab != .keymap) {
            return error.KeymapEditorMissing;
        }
    }
    if (options.capture == null or options.capture_view == .settings) {
        if (options.capture == null) {
            window.ctx.input.pushKey(.{ .key = .f10 });
            window.frame();
        }
        window.ctx.input.pushKey(.{ .key = .enter });
        window.frame();
        if (app.shell.menu.open or !app.shell.preferences.open) return error.SettingsMissing;
        if (options.capture == null) {
            const before = app.shell.locale;
            try clickWindow(window, before.text(.settings_language));
            // Smoke must not change portable user settings.
            const choice = if (before == .en) "简体中文" else "English";
            for (window.ctx.nodes.items) |node| {
                if (node.interactive and std.mem.eql(u8, node.name orelse continue, choice)) break;
            } else return error.LocaleChoicesMissing;
            window.ctx.input.pushKey(.{ .key = .escape });
            window.frame();
            if (!app.shell.preferences.open) return error.SettingsClosedOnDropdownDismissal;
        }
    }
    if (options.capture == null or options.capture_view == .extensions) {
        // Reaches the page through the app menu, then exercises filtering without I/O.
        app.shell.preferences.open = false;
        app.shell.menu.open = false;
        window.frame();
        app.shell.dispatchCommand(&window.ctx, .open_extensions);
        window.frame();
        if (!app.shell.extensions_open or app.shell.active_tab != .extensions)
            return error.ExtensionsPageMissing;
        if (options.capture == null) {
            app.shell.extensions.status = .not_installed;
            window.frame();
            app.shell.extensions.status = .all;
            window.frame();
        }
    }
}

/// Checks real ConPTY sessions, including input routing, hide/show, and tab close.
pub fn checkTerminal(app: *Workbench) !void {
    const window = app.window;
    const pane = app.shell.terminal.?;
    const tabs = &app.shell.terminal_tabs;
    if (tabs.len != 0 or app.shell.terminalOpen()) return error.TerminalStartedTooEarly;
    const toggle = app.shell.locale.text(.terminal);
    try clickWindow(window, toggle);
    const session = app.terminals.processes[0] orelse return error.TerminalDidNotStart;
    window.frame();
    const field = app.shell.locale.text(.terminal_screen);
    for (window.ctx.nodes.items) |node| {
        if (node.id == window.ctx.focus and std.mem.eql(u8, node.name orelse "", field)) break;
    } else return error.TerminalNotFocused;

    window.ctx.input.pushText("for %i in (zigui-terminal) do @echo %i-ready");
    window.frame();
    try waitForTerminal(app, "for %i in (zigui-terminal)");
    window.ctx.input.pushKey(.{ .key = .enter });
    window.frame();
    try waitForTerminal(app, "zigui-terminal-ready");
    try clickWindow(window, toggle);
    if (app.shell.terminalOpen() or app.terminals.processes[0] != session) return error.TerminalDidNotHide;
    try clickWindow(window, toggle);
    if (!app.shell.terminalOpen() or app.terminals.processes[0] != session or pane.status != .running or
        !screenHas(pane.screen, "zigui-terminal-ready")) return error.TerminalNotReused;

    const zh = app.shell.locale == .zh_cn;
    const dir = session.directoryName();
    const title = try std.fmt.allocPrint(app.allocator, "{s} — cmd.exe", .{dir.slice()});
    defer app.allocator.free(title);
    try clickWindow(window, if (zh) "新建终端" else "New Terminal");
    window.frame();
    const other = app.terminals.processes[1] orelse return error.SecondTerminalDidNotStart;
    if (other == session or tabs.active != tabs.storage[1].id or screenHas(pane.screen, "zigui-terminal-ready"))
        return error.TerminalSessionsNotIndependent;
    window.ctx.input.pushText("set ZIGUI_TERMINAL_SMOKE=second-session");
    window.frame();
    window.ctx.input.pushKey(.{ .key = .enter });
    window.frame();
    try waitForTerminal(app, "ZIGUI_TERMINAL_SMOKE=second-session");
    try clickOccurrence(window, title, 0);
    window.frame();
    if (tabs.active != tabs.storage[0].id or !screenHas(pane.screen, "zigui-terminal-ready") or screenHas(pane.screen, "second-session"))
        return error.TerminalSwitchLostScreen;
    try clickOccurrence(window, title, 1);
    window.frame();
    window.ctx.input.pushText("echo A%ZIGUI_TERMINAL_SMOKE%B");
    window.frame();
    window.ctx.input.pushKey(.{ .key = .enter });
    window.frame();
    try waitForTerminal(app, "Asecond-sessionB");
    const close = try std.fmt.allocPrint(app.allocator, "{s}: {s}", .{ if (zh) "关闭终端会话" else "Close terminal session", title });
    defer app.allocator.free(close);
    try clickOccurrence(window, close, 1);
    window.frame();
    if (tabs.len != 1 or app.terminals.processes[1] != null or app.terminals.processes[0] != session or
        !screenHas(pane.screen, "zigui-terminal-ready")) return error.TerminalCloseAffectedOtherSession;
    try clickWindow(window, toggle);
}

fn waitForTerminal(app: *Workbench, needle: []const u8) !void {
    const deadline = std.Io.Timestamp.now(app.io, .awake).nanoseconds + 7 * std.time.ns_per_s;
    while (!screenHas(app.shell.terminal.?.screen, needle)) {
        if (std.Io.Timestamp.now(app.io, .awake).nanoseconds >= deadline)
            return error.TerminalSmokeTimedOut;
        try app.io.sleep(.fromMilliseconds(10), .awake);
        app.window.frame();
    }
}

fn screenHas(screen: @import("autocode_terminal_contract").Screen, needle: []const u8) bool {
    const cols = screen.size.cols;
    if (needle.len > cols or cols == 0) return false;
    for (0..screen.cells.len / cols) |row| {
        const line = screen.cells[row * cols ..][0..cols];
        for (0..cols - needle.len + 1) |i| {
            for (line[i..][0..needle.len], needle) |cell, ch| {
                if (cell.chars[0] != ch) break;
            } else return true;
        }
    }
    return false;
}

fn checkSettingsWindow(app: *Workbench) !void {
    const window = app.window;
    app.shell.dispatchCommand(&window.ctx, .open_model_services);
    try settings_window.open(app, false, null);
    const child = app.settings_window.?;
    if (child == window or child.pixmap == null or !app.shell.preferences.detached) return error.SettingsWindowMissing;
    try clickWindow(child, app.shell.locale.text(.coding_partners));
    if (app.shell.preferences.section != .partners) return error.CodingPartnersMissing;
    try clickWindow(child, app.shell.locale.text(.model_services));
    if (app.shell.preferences.section != .services) return error.ModelServicesMissing;
    const page = &app.shell.preferences;
    page.showLogs();
    const saved_visibility = page.logs.visible;
    defer page.logs.visible = saved_visibility;
    page.logs.visible = false;
    child.frame();
    const search = if (app.shell.locale == .en) "Search logs" else "搜索日志";
    for (child.ctx.nodes.items) |node| {
        if (node.interactive and std.mem.eql(u8, node.name orelse "", search)) return error.HiddenLogViewerVisible;
    }
    page.logs.visible = true;
    child.frame();
    child.frame();
    for (child.ctx.nodes.items) |node| {
        if (node.interactive and std.mem.eql(u8, node.name orelse "", search)) break;
    } else return error.LogViewerMissing;
    if (page.logs.snapshot == null) return error.LogViewerSnapshotMissing;
    try clickWindow(child, "Close");
    child.pump();
    if (!child.closed or app.shell.preferences.open or window.closed) return error.SettingsWindowCloseFailed;
}

test "log viewer detached switch respects pinned and live log levels" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var config = try settings.Config.load(t.allocator, t.io, tmp.dir);
    defer config.deinit();
    var text = try ui.platform.DirectWriteText.init(t.allocator, .{});
    defer text.deinit();
    var window: ui.platform.Window = undefined;
    const base = @import("zigui_base");
    var threshold: std.atomic.Value(u8) = .init(@backingInt(base.log.Level.info));
    var app: Workbench = .{
        .allocator = t.allocator,
        .io = t.io,
        .config = &config,
        .config_dir = tmp.dir,
        .window = &window,
        .log = .disabled,
        .log_level_runtime = &threshold,
        .log_level_pinned = true,
        .terminal_fixture = true,
        .shell = .{ .locale = .zh_cn },
    };
    try window.init(t.allocator, text.system(), ui.View.init(&app.shell, @TypeOf(app.shell).view), .{
        .visible = false,
        .gpu = null,
        .theme = .dark,
    });
    defer window.deinit();
    var memory = settings_log_viewer.LogMemorySink.init(t.allocator, t.io);
    defer memory.deinit();
    defer app.deinit();
    settings_log_viewer.installLogViewer(&app, tmp.dir, &memory);
    settings_projection.projectGeneral(&app);
    app.shell.preferences.showLogs();
    try settings_window.open(&app, false, null);
    const child = app.settings_window.?;
    for ([_]bool{ true, false }) |visible| {
        try clickWindow(child, "显示后台日志");
        child.frame();
        try t.expectEqual(visible, app.shell.preferences.logs.visible);
        var reloaded = try settings.Config.load(t.allocator, t.io, tmp.dir);
        defer reloaded.deinit();
        try t.expectEqual(visible, reloaded.general.log_visible);
        var has_search = false;
        for (child.ctx.nodes.items) |node| {
            if (node.interactive and std.mem.eql(u8, node.name orelse "", "搜索日志")) has_search = true;
        }
        try t.expectEqual(visible, has_search);
    }
    const logger: base.Logger = .{ .sink = memory.sink(null), .min_level = .debug, .shared_min_level = &threshold };
    settings_changes.saveGeneral(&app, .{ .log_level = .err });
    try t.expectEqual(.info, app.shell.preferences.logs.level);
    try t.expect(logger.enabled(.info));
    threshold.store(@backingInt(base.log.Level.warn), .monotonic);
    settings_projection.projectGeneral(&app);
    try t.expectEqual(.warn, app.shell.preferences.logs.level);
    try t.expectEqual(.info, config.general.log_level);
    app.log_level_pinned = false;
    settings_projection.projectGeneral(&app);
    child.frame();
    try clickWindow(child, "显示后台日志");
    child.frame();
    const names = [_][]const u8{ "调试", "信息", "警告", "错误" };
    for (std.enums.values(base.log.Level), names) |minimum, name| {
        try clickWindow(child, "日志级别");
        try clickWindow(child, name);
        child.frame();
        try t.expectEqual(minimum, app.shell.preferences.logs.level);
        try t.expectEqual(@as(u32, 0), child.ctx.duplicates);
        var reloaded = try settings.Config.load(t.allocator, t.io, tmp.dir);
        defer reloaded.deinit();
        try t.expectEqual(minimum, reloaded.general.log_level);
        for (std.enums.values(base.log.Level)) |level| {
            try t.expectEqual(@backingInt(level) >= @backingInt(minimum), logger.enabled(level));
        }
    }
}

pub fn clickWindow(window: *ui.platform.Window, label: []const u8) !void {
    return clickOccurrence(window, label, 0);
}

fn clickOccurrence(window: *ui.platform.Window, label: []const u8, occurrence: usize) !void {
    var remaining = occurrence;
    for (window.ctx.nodes.items) |node| {
        if (!node.interactive or !std.mem.eql(u8, node.name orelse continue, label)) continue;
        if (remaining != 0) {
            remaining -= 1;
            continue;
        }
        window.ctx.input.pointer = node.rect.center();
        window.ctx.input.pointer_down = true;
        window.ctx.input.pressed = true;
        window.frame();
        window.ctx.input.pointer_down = false;
        window.ctx.input.released = true;
        window.frame();
        return;
    }
    return error.SettingsControlMissing;
}
