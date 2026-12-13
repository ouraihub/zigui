//! Launcher-local draft. Never changes manual launch or attach inputs.
const std = @import("std");
const ui = @import("zigui_ui");
const Locale = @import("autocode_i18n").Locale;
const tr = @import("../settings/settings_content.zig").localized;
const View = @import("debugger_view.zig").State;
pub const Form = struct {
    pub const Field = enum { label, target, url, runtime, node_adapter, source, line };
    fields: std.EnumArray(Field, ui.EditBuffer),
    server: ?usize = null,
    missing_task: ?[]const u8 = null,

    pub fn init(a: std.mem.Allocator) Form {
        var result: Form = undefined;
        result.server = null;
        result.missing_task = null;
        for (std.enums.values(Field)) |key| {
            var value = ui.EditBuffer.init(a);
            value.max_bytes = if (key == .line) 10 else 4096;
            value.reject_nul = true;
            result.fields.set(key, value);
        }
        return result;
    }

    pub fn deinit(self: *Form) void {
        for (std.enums.values(Field)) |key| self.fields.getPtr(key).deinit();
    }

    pub fn text(self: *const Form, key: Field) []const u8 {
        return std.mem.trim(u8, self.fields.getPtrConst(key).text(), " \t");
    }
};

pub fn actions(view: *View, c: *ui.Context, l: Locale, title: []const u8, row: usize) void {
    for ([_]struct { key: []const u8, caption: []const u8, icon: ui.Icon, request: @FieldType(View, "request") }{
        .{ .key = "edit-profile", .caption = tr(l, "Edit configuration", "编辑配置"), .icon = .pencil, .request = .edit_browser_profile },
        .{ .key = "delete-profile", .caption = tr(l, "Delete configuration", "删除配置"), .icon = .trash, .request = .request_profile_delete },
    }) |action| {
        const name = c.alloc().print("{s}: {s}", .{ action.caption, title }) catch @panic("profile action");
        const button = ui.iconButton(c, action.key, name, action.icon, .{ .size = 26, .icon_size = 14 });
        ui.tooltip(c, button.id, action.caption);
        if (button.clicked) {
            view.launcher.choice = row;
            view.request = action.request;
        }
    }
}

pub fn dialog(view: *View, title: []const u8, editor: *?Form, c: *ui.Context, l: Locale, notice: ?[]const u8) void {
    ui.text(c, if (editor.* != null) tr(l, "Edit browser configuration", "编辑浏览器调试配置") else tr(l, "Delete browser configuration?", "删除浏览器调试配置？"), .{});
    if (notice) |message| ui.text(c, message, .{ .wrap = true });
    if (editor.*) |*form| {
        const pane = ui.div(c).wFull().h(0).grow(1).gap(c.theme.controls.inset).scrollY();
        draw(view, form, c, l);
        pane.end();
    } else {
        ui.text(c, title, .{ .wrap = true });
        ui.text(c, tr(l, "Only this entry in debug.json will be removed.", "仅删除 debug.json 中的这一条配置。"), .{ .wrap = true, .color = c.theme.muted });
        ui.div(c).h(0).grow(1).end();
    }
    ui.divider(c);
    const footer = ui.div(c).row().wFull().gap(6);
    defer footer.end();
    ui.spacer(c);
    if (ui.button(c, tr(l, "Cancel", "取消"), .{ .key = "profile-cancel" }).clicked) view.request = .cancel_browser_profile;
    if (editor.* != null) {
        if (ui.button(c, tr(l, "Save changes", "保存修改"), .{ .key = "profile-save", .disabled = !view.launcher.allowed }).clicked) view.request = .save_browser_profile;
    } else if (ui.button(c, tr(l, "Delete", "删除"), .{ .key = "profile-delete-confirm", .disabled = !view.launcher.allowed }).clicked) view.request = .delete_browser_profile;
}

fn draw(view: *View, form: *Form, c: *ui.Context, l: Locale) void {
    _ = field(c, l, &form.fields, .label, tr(l, "Configuration name", "配置名称"), "", null);
    if (field(c, l, &form.fields, .runtime, tr(l, "Node.js executable path (optional)", "Node.js 可执行文件路径（可选）"), "node.exe (PATH)", tr(l, "Browse for Node.js", "浏览 Node.js"))) view.request = .pick_runtime;
    if (field(c, l, &form.fields, .node_adapter, tr(l, "js-debug entry script", "js-debug 入口脚本"), "dapDebugServer.js", tr(l, "Browse for js-debug", "浏览 js-debug"))) view.request = .pick_node_adapter;
    if (field(c, l, &form.fields, .target, tr(l, "Browser executable", "浏览器可执行文件"), "chrome.exe / msedge.exe", tr(l, "Browse for Chrome or Edge", "浏览 Chrome 或 Edge"))) view.request = .pick_target;
    _ = field(c, l, &form.fields, .url, tr(l, "Local page URL", "本机页面 URL"), "http://127.0.0.1:5173/", null);
    const label = tr(l, "Development server task", "开发服务器任务");
    ui.text(c, label, .{});
    const picked = serverSelect(c, l, label, view.launcher.server_tasks, form.server, form.missing_task);
    if (picked) |i| {
        if (i <= view.launcher.server_tasks.len) {
            form.server = if (i > 0) i - 1 else null;
            form.missing_task = null;
        }
    }
    if (form.missing_task != null) ui.text(c, tr(l, "Task unavailable. Choose another task or no server.", "原任务不可用，请选择其他任务或不启动服务器。"), .{ .wrap = true, .color = c.theme.muted });
    if (form.server != null) ui.text(c, tr(l, "Use 127.0.0.1 and the task's fixed port in the page URL.", "请在页面 URL 中填写 127.0.0.1 和任务监听的固定端口。"), .{ .wrap = true, .color = c.theme.muted });
    _ = field(c, l, &form.fields, .source, tr(l, "Breakpoint source (optional)", "断点源文件（可选）"), "src/main.ts", null);
    _ = field(c, l, &form.fields, .line, tr(l, "Breakpoint line (optional)", "断点行号（可选）"), "", null);
}

fn field(c: *ui.Context, l: Locale, fields: *std.EnumArray(Form.Field, ui.EditBuffer), name: Form.Field, label: []const u8, hint: []const u8, browse: ?[]const u8) bool {
    const buffer = fields.getPtr(name);
    if (browse) |caption| return browseField(c, l, @tagName(name), label, hint, caption, buffer, false);
    ui.text(c, label, .{ .wrap = true });
    _ = ui.textField(c, label, buffer, .{ .key = @tagName(name), .placeholder = hint });
    return false;
}

pub fn serverSelect(c: *ui.Context, l: Locale, label: []const u8, tasks: []const []const u8, selected: ?usize, missing: ?[]const u8) ?usize {
    const names = c.alloc().alloc([]const u8, tasks.len + 1 + @intFromBool(missing != null)) catch @panic("debugger task labels");
    names[0] = tr(l, "Do not start a server", "不启动服务器");
    @memcpy(names[1..][0..tasks.len], tasks);
    if (missing) |task| names[names.len - 1] = task;
    const index = if (missing != null) names.len - 1 else if (selected) |i| i + 1 else 0;
    return ui.select(c, label, names, index, .{ .key = "server-task", .width = 280, .disabled = names.len == 1 }).picked;
}

pub fn browseField(c: *ui.Context, l: Locale, key: []const u8, label: []const u8, hint: []const u8, browse: []const u8, value: *ui.EditBuffer, disabled: bool) bool {
    ui.text(c, label, .{ .wrap = true });
    c.key(key);
    const row = ui.div(c).row().wFull().itemsCenter().gap(c.theme.controls.gap);
    defer row.end();
    const input = ui.div(c).w(0).grow(1);
    _ = ui.textField(c, label, value, .{ .key = "value", .placeholder = hint });
    input.end();
    return ui.button(c, tr(l, "Browse…", "浏览…"), .{ .key = "browse", .accessible_name = browse, .disabled = disabled }).clicked;
}
