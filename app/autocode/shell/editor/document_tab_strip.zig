//! Per-document tab controls. Paths and draft lifetimes belong to the host.
const std = @import("std");
const ui = @import("zigui_ui");
const Shell = @import("../root.zig").Shell;
const center = @import("../layout/center.zig");
const docs = @import("document_tabs.zig");
const tr = @import("../settings/settings_content.zig").localized;

/// Whether an inline definition or reference result owns the document pane.
pub fn resultsActive(app: *const Shell) bool {
    const results = app.workspace.definition_results orelse return false;
    return results.mode == .multi_buffer and results.open and results.active;
}

/// Renders inline results separately from the underlying source file tab.
pub fn resultsTab(app: *Shell, c: *ui.Context) void {
    const results = if (app.workspace.definition_results) |*value| value else return;
    if (results.mode != .multi_buffer or !results.open) return;
    const prefs = &app.workspace.editor_settings;
    if (!prefs.flag(.preview_tabs_enabled, null)) results.preview = false;
    c.key("results-tab-controls");
    const row = ui.div(c).row().hFull().itemsCenter().shrink(0);
    defer row.end();
    const label = results.title(app.locale);
    const active = results.active and app.active_tab == .workspace;
    const hover = if (c.rectOf(row.id())) |rect| rect.contains(c.input.pointer) else false;
    const close = prefs.choice(Close, .tabs_show_close_button, null);
    const show_close = close == .always or (close == .hover and (active or hover));
    const left = prefs.choice(enum { left, right }, .tabs_close_position, null) == .left;
    const close_left = show_close and left and resultClose(app, c);
    const tab = ui.workbench_controls.tabContent(c, "definition-results-tab", label, active);
    ui.text(c, label, .{ .color = if (results.preview) c.theme.muted else c.theme.text });
    tab.box.end();
    if (tab.response.clicked) {
        if (c.input.double_click) results.preview = false;
        results.active = true;
        app.revealWorkspace();
        c.changed = true;
    }
    if (close_left or (show_close and !left and resultClose(app, c))) {
        results.open = false;
        app.focus_request = .center;
        c.changed = true;
    }
}

fn resultClose(app: *const Shell, c: *ui.Context) bool {
    const label = tr(app.locale, "Close results tab", "关闭结果标签页");
    return ui.iconButton(c, "close-results-tab", label, .close, .{ .size = 24 }).clicked;
}

fn selectSource(app: *Shell, c: *ui.Context) void {
    if (app.workspace.definition_results) |*results| results.active = false;
    app.revealWorkspace();
    c.changed = true;
}

pub fn pinned(app: *Shell, c: *ui.Context, height: f32) void {
    c.key("pinned-tabs");
    const row = ui.div(c).row().wFull().h(height).shrink(0).px(c.theme.controls.inset)
        .itemsCenter().scrollX().bg(c.theme.title_background orelse c.theme.surface);
    defer row.end();
    draw(app, c, 0, app.center.tabs.pinned);
}

pub fn draw(app: *Shell, c: *ui.Context, start: usize, end: usize) void {
    const tabs = &app.center.tabs;
    for (start..end) |i| {
        const item = &tabs.list.items[i];
        const selected = if (app.workspace.selection) |path| docs.samePath(path, item.path) else false;
        const dirty = (selected and app.workspace.edit_dirty) or docs.isDraft(item.path, app.workspace.drafts);
        if (dirty) item.preview = false;
        if (selected) {
            item.diagnostic = null;
            const publication = app.workspace.lsp.diagnostic_publication;
            if (!app.workspace.masked and !app.workspace.edit_private and
                (app.workspace.edit == null or (publication != null and publication.?.revision == app.workspace.edit.?.revision)))
            {
                for (app.workspace.lsp.diagnostic_lines) |d| switch (d.severity) {
                    .@"error" => {
                        item.diagnostic = .err;
                        break;
                    },
                    .warning => item.diagnostic = .warning,
                    else => {},
                };
            }
        }
        switch (drawItem(app, c, item.path, item, selected, dirty)) {
            .none => {},
            .select, .promote => {
                if (c.input.double_click) item.preview = false;
                if (!selected) center.stageTab(app, item.path, .tab) else selectSource(app, c);
            },
            .pin => {
                tabs.togglePin(i);
                c.changed = true;
                return;
            },
            .close => {
                app.center.removeDocument(app, c.gpa, i, selected);
                c.changed = true;
                return;
            },
        }
    }
}

pub fn fallback(app: *Shell, c: *ui.Context) bool {
    if (app.workspace.selection) |path| {
        const selected = app.active_tab == .workspace and !resultsActive(app);
        switch (drawItem(app, c, path, null, true, app.workspace.edit_dirty)) {
            .select, .promote => if (!selected) {
                selectSource(app, c);
            },
            .close => return true,
            else => {},
        }
    } else {
        if (ui.tabButton(c, "workspace", app.locale.text(.workspace), app.active_tab == .workspace).clicked) app.active_tab = .workspace;
        if (!app.general.accessible_mode and app.workspace.editor_settings.choice(Close, .tabs_show_close_button, null) != .hidden)
            return ui.iconButton(c, "close-workspace", app.locale.text(.close_tab), .close, .{ .size = 24 }).clicked;
    }
    return false;
}

const Action = enum { none, select, promote, pin, close };
const Close = enum { always, hover, hidden };

fn drawItem(app: *Shell, c: *ui.Context, path: []const u8, item: ?*const docs.Item, selected: bool, dirty: bool) Action {
    const prefs = &app.workspace.editor_settings;
    const th = c.theme;
    const active = selected and app.active_tab == .workspace and !resultsActive(app);
    const label = c.alloc().dupe(u8, std.Io.Dir.path.basename(path)) catch @panic("file tab label");
    c.key(path);
    const group = ui.div(c).row().hFull().shrink(0).itemsCenter();
    defer group.end();
    const hovered = if (c.rectOf(group.id())) |rect| rect.contains(c.input.pointer) else false;
    const close = !dirty and switch (prefs.choice(Close, .tabs_show_close_button, null)) {
        .always => true,
        .hover => hovered or active,
        .hidden => false,
    };
    const left = prefs.choice(enum { left, right }, .tabs_close_position, null) == .left;
    if (close and left and closeButton(app, c)) return .close;
    const clicked = blk: {
        const tab = ui.workbench_controls.tabContent(c, "file", label, active);
        defer tab.box.end();
        if (prefs.flag(.tabs_file_icons, null)) app.workspace.icons.file(c, label);
        var color = if (item != null and item.?.preview) th.muted else th.text;
        if (item) |entry| {
            if (prefs.flag(.tabs_git_status, null) and prefs.flag(.git_enable_status, null) and !prefs.flag(.git_disable_git, null)) if (entry.git) |git| {
                color = switch (git) {
                    .added => .hex(0x41a467),
                    .modified => th.accent,
                    .deleted => .hex(0xd35b5b),
                };
            };
            const diagnostics = prefs.choice(enum { off, errors, all }, .tabs_show_diagnostics, null);
            if (prefs.flag(.tabs_file_icons, null) and diagnostics != .off) if (entry.diagnostic) |d| {
                if (d == .err or diagnostics == .all) dot(c, if (d == .err) .hex(0xd35b5b) else .hex(0xc58a32));
            };
        }
        ui.text(c, label, .{ .color = color, .truncate = true });
        if (dirty) dot(c, th.muted);
        break :blk tab.response.clicked;
    };
    if (close and !left and closeButton(app, c)) return .close;
    if (item) |entry| if (active or hovered or entry.pinned) {
        const pin_label = if (entry.pinned) tr(app.locale, "Unpin Tab", "取消固定标签页") else tr(app.locale, "Pin Tab", "固定标签页");
        if (ui.iconButton(c, "pin", pin_label, .pin, .{ .size = 24, .selected = entry.pinned }).clicked) return .pin;
    };
    if (clicked) return if (c.input.double_click) .promote else .select;
    return .none;
}

fn closeButton(app: *const Shell, c: *ui.Context) bool {
    return ui.iconButton(c, "close", app.locale.text(.close_tab), .close, .{ .size = 24 }).clicked;
}

fn dot(c: *ui.Context, color: ui.Color) void {
    const canvas = ui.canvas(c, .{ .width = .{ .px = 8 }, .height = .{ .px = 8 } });
    canvas.circle(.{ .x = 4, .y = 4 }, 2.5, color);
}
