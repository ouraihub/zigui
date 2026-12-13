//! Responsive log preferences and header actions. The viewer applies returned requests.
const std = @import("std");
const ui = @import("zigui_ui");
const Locale = @import("autocode_i18n").Locale;
const General = @import("autocode_settings_contract").General;
const tr = @import("../settings/settings_content.zig").localized;

/// Snapshot of the host preferences, without access to the log source or records.
pub const Preferences = struct {
    visible: bool,
    level: General.LogLevel,
    level_pinned: bool,
    has_source: bool,
};

/// First focusable control and any preference requested during this frame.
pub const PreferenceResult = struct {
    focus: ?ui.Id,
    requested: ?General.Change,
};

/// Draw the controls that remain available when the log list is hidden.
pub fn drawPreferences(
    c: *ui.Context,
    l: Locale,
    width: f32,
    prefs: Preferences,
) PreferenceResult {
    var requested: ?General.Change = null;
    const m = c.theme.controls;
    const stacked = width < c.theme.font_size * 20;
    const title = tr(l, "Show background logs", "显示后台日志");
    var visible = prefs.visible;
    const display = preferenceRow(c, stacked);
    preferenceText(c, if (stacked) width else width - 2 * m.toggle_height - m.gap, title, tr(
        l,
        "Logs are read only while this page is open. Background writing continues.",
        "日志只在此页打开时读取，不影响后台写入。",
    ));
    if (ui.toggleStyled(c, title, &visible, .{
        .key = "logs-visible",
        .show_label = false,
    }).clicked) requested = .{ .log_visible = visible };
    const focus = c.preferredFocusWithin(display.id());
    display.end();
    ui.divider(c);
    const select_width = @min(width, @max(100, c.theme.font_size * 7));
    const level_label = tr(l, "Log level", "日志级别");
    const level = preferenceRow(c, stacked);
    const level_hint = if (prefs.level_pinned)
        tr(l, "Controlled by AUTOCODE_LOG.", "已由环境变量 AUTOCODE_LOG 指定，此处设置不生效。")
    else
        tr(l, "Use Debug for troubleshooting. Changes apply immediately.", "排查问题时打开调试级别，立即生效。");
    const hint_width = if (stacked) width else width - select_width - m.gap;
    preferenceText(c, hint_width, level_label, level_hint);
    if (!stacked) ui.spacer(c);
    const levels = std.enums.values(General.LogLevel);
    var labels: [levels.len][]const u8 = undefined;
    for (levels, &labels) |value, *label| label.* = switch (value) {
        .debug => tr(l, "Debug", "调试"),
        .info => tr(l, "Info", "信息"),
        .warn => tr(l, "Warning", "警告"),
        .err => tr(l, "Error", "错误"),
    };
    const picked = ui.select(c, level_label, &labels, @backingInt(prefs.level), .{
        .key = "log-level",
        .width = select_width,
        .disabled = prefs.level_pinned or !prefs.has_source,
    });
    if (picked.picked) |index| {
        const value = levels[index];
        if (value != prefs.level) requested = .{ .log_level = value };
    }
    level.end();
    ui.divider(c);
    return .{ .focus = focus, .requested = requested };
}

/// Whether to reset the list, how to size it, and which actions were activated.
pub const Header = struct {
    changed: bool,
    stacked: bool,
    refresh: bool,
    copy: bool,
    open: bool,
};

/// Expose only available actions and let the viewer retain pending host requests.
pub fn drawHeader(
    c: *ui.Context,
    l: Locale,
    width: f32,
    count: usize,
    issues: *bool,
    has_source: bool,
    has_folder: bool,
) Header {
    const m = c.theme.controls;
    const issue = tr(l, "Issues only", "只看问题");
    const refresh_label = tr(l, "Refresh", "刷新");
    const copy_label = tr(l, "Copy current logs", "复制当前日志");
    const folder_label = tr(l, "Open log folder", "打开日志目录");
    const pad_x = @max(5, m.inset);
    const actions_w = textWidth(c, refresh_label) + textWidth(c, copy_label) +
        textWidth(c, folder_label) + 6 * pad_x + 2 * m.gap;
    const issue_w = textWidth(c, issue) + 2 * m.toggle_height + m.gap;
    const stacked = width < c.theme.font_size * 11 + actions_w + issue_w + 2 * m.gap + 4;
    const header = ui.div(c).wFull().gap(m.gap).shrink(0);
    defer header.end();
    if (!stacked) _ = header.row().itemsCenter();
    const heading = ui.div(c).gap(2);
    _ = heading.w(if (stacked) width else @max(0, width - actions_w - issue_w - 2 * m.gap - 4));
    ui.text(c, tr(l, "Background logs", "后台日志"), .{
        .size = c.theme.font_size * 1.14,
        .weight = .semibold,
    });
    ui.textf(c, .{ .size = rowFont(c), .color = c.theme.muted, .wrap = true }, "{s}{d}{s}", .{
        tr(l, "Recent ", "最近 "),
        count,
        tr(l, " records · Local time · refreshes every 2 s", " 条 · 本地时间 · 每 2 秒刷新"),
    });
    heading.end();
    const controls = ui.div(c).gap(m.gap).shrink(0).itemsStart();
    defer controls.end();
    if (width >= actions_w + issue_w + m.gap) {
        _ = controls.row().w(actions_w + issue_w + m.gap + 4).itemsCenter();
    }
    const changed = ui.toggleStyled(c, issue, issues, .{ .key = "logs-issues" }).clicked;
    const actions = ui.div(c).gap(m.gap).itemsStart();
    defer actions.end();
    if (width >= actions_w) _ = actions.row().w(actions_w + 2).itemsCenter();
    const refresh = ui.button(c, refresh_label, .{
        .key = "log-refresh",
        .pad_x = pad_x,
        .disabled = !has_source,
    }).clicked;
    const copy = ui.button(c, copy_label, .{
        .key = "log-copy",
        .pad_x = pad_x,
        .disabled = count == 0 or c.clipboard == null,
    }).clicked;
    const open = ui.button(c, folder_label, .{
        .key = "log-open",
        .pad_x = pad_x,
        .disabled = !has_folder,
    }).clicked;
    return .{
        .changed = changed,
        .stacked = stacked,
        .refresh = refresh,
        .copy = copy,
        .open = open,
    };
}

fn preferenceRow(c: *ui.Context, stacked: bool) ui.Div {
    const row = ui.div(c).wFull().shrink(0).gap(c.theme.controls.gap).py(c.theme.controls.gap);
    return if (stacked) row.itemsStart() else row.row().itemsCenter();
}

fn preferenceText(c: *ui.Context, width: f32, title: []const u8, hint: []const u8) void {
    const text = ui.div(c).gap(2);
    defer text.end();
    _ = text.w(@max(0, width));
    ui.text(c, title, .{ .weight = .semibold, .wrap = true });
    ui.text(c, hint, .{ .size = rowFont(c), .color = c.theme.muted, .wrap = true });
}

/// Secondary label size shared by the controls and the record list.
pub fn rowFont(c: *const ui.Context) f32 {
    return @max(11, c.theme.font_size * 0.83);
}

fn textWidth(c: *ui.Context, text: []const u8) f32 {
    return c.text.width(text, c.theme.textStyle(.{}));
}
