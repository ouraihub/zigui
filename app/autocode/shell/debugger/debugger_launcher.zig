//! Searchable task, scenario and process picker for the debugger's + button.
const std = @import("std");
const ui = @import("zigui_ui");
const Locale = @import("autocode_i18n").Locale;
const tr = @import("../settings/settings_content.zig").localized;
const View = @import("debugger_view.zig").State;
const profile_ui = @import("debugger_profile_form.zig");

/// Actions handled by the workbench after the debugger UI finishes its frame.
pub const Intent = enum {
    prepare,
    save_browser_profile,
    edit_browser_profile,
    request_profile_delete,
    delete_browser_profile,
    cancel_browser_profile,
    pause,
    continue_target,
    next,
    step_in,
    step_out,
    stop,
    docs,
    rerun,
    pick_target,
    pick_runtime,
    pick_cwd,
    pick_node_adapter,
    launcher_choice,
    edit_scenarios,
    edit_tasks,
    refresh_processes,
};

pub const Mode = enum { run, debug, attach, launch };
pub const Row = struct {
    title: []const u8,
    detail: []const u8 = "",
    command_line: ?[]const u8 = null,
    index: ?usize = null,
    browser_profile: bool = false,
};
pub const State = struct {
    mode: Mode = .debug,
    query: ?ui.EditBuffer = null,
    cursor: usize = 0,
    rows: []const Row = &.{},
    failed: bool = false,
    choice: ?usize = null,
    focus_search: bool = true,
    has_history: bool = false,
    allowed: bool = false,
    notice: ?View.Status = null,
    attach_adapter: ?View.Adapter = null,
    server_tasks: []const []const u8 = &.{},
    server_task: ?usize = null,
    profile: ?struct { row: usize, title: []const u8, form: ?profile_ui.Form = null } = null,

    pub fn clearProfile(self: *State) void {
        if (self.profile) |*profile| if (profile.form) |*form| form.deinit();
        self.profile = null;
    }

    pub fn reset(self: *State, mode: Mode) void {
        self.mode = mode;
        self.notice = null;
        if (self.query) |*query| query.setText("") catch {};
        self.cursor = 0;
        self.focus_search = true;
    }
};

pub fn tabs(state: *State, c: *ui.Context, l: Locale) void {
    const rail = ui.div(c).row().wFull().scrollX();
    defer rail.end();
    const row = ui.div(c).row().rounded(c.theme.radius).border(c.theme.border, c.theme.controls.stroke);
    defer row.end();
    for ([_]Mode{ .run, .debug, .attach, .launch }) |mode| {
        const name = switch (mode) {
            .run => tr(l, "Run", "运行"),
            .debug => tr(l, "Debug", "调试"),
            .attach => tr(l, "Attach", "附加"),
            .launch => tr(l, "Launch", "启动"),
        };
        if (ui.tabButton(c, @tagName(mode), name, state.mode == mode).clicked and state.mode != mode) {
            state.reset(mode);
            // Row data belongs to the old mode until the host publishes the new list.
            state.rows = &.{};
            state.failed = false;
            state.has_history = false;
            c.changed = true;
        }
    }
}

/// Draws the launcher dialog; the host processes the resulting intent after the frame.
pub fn dialog(view: *View, c: *ui.Context, l: Locale, notice: ?[]const u8, status: []const u8) void {
    const mode = view.launcher.mode;
    const editing = if (view.launcher.profile) |profile| profile.form != null else false;
    const size: ui.Size = .{ .w = 550, .h = if (editing or mode == .launch or mode == .attach) 480 else 270 };
    const form = ui.commandDialog(c, "debugger-setup-dialog", &view.setup, size) orelse return;
    defer form.end();
    form.setName(tr(l, "Debug launcher", "调试启动器"));
    if (view.launcher.profile) |*profile| {
        profile_ui.dialog(view, profile.title, &profile.form, c, l, notice);
        if (c.focus == 0) c.setFocus(c.preferredFocusWithin(form.panel.id()) orelse 0);
        return;
    }
    tabs(&view.launcher, c, l);
    if (view.launcher.mode == .launch) {
        const fields = ui.div(c).wFull().h(0).grow(1).gap(c.theme.controls.inset).scrollY();
        drawFields(view, c, l, notice orelse if (!view.eligible) status else null);
        fields.end();
        ui.divider(c);
        const footer = ui.div(c).row().wFull().scrollX();
        defer footer.end();
        const edit = tr(l, "Edit in debug.json", "在 debug.json 中编辑");
        if (ui.button(c, edit, .{ .key = "edit", .disabled = !view.launcher.allowed }).clicked)
            view.request = .edit_scenarios;
        ui.spacer(c);
        if (view.adapter == .browser and ui.button(c, tr(l, "Save to debug.json", "保存到 debug.json"), .{
            .key = "save-browser-profile",
            .disabled = !view.eligible,
        }).clicked) view.request = .save_browser_profile;
        const start = tr(l, "Start", "启动调试");
        if (ui.button(c, start, .{ .key = "prepare", .disabled = !view.eligible }).clicked) {
            view.lower = .console;
            view.expanded = false;
            view.request = .prepare;
            form.dismiss();
        }
    } else {
        if (notice) |message| ui.text(c, message, .{ .wrap = true, .color = c.theme.muted });
        draw(view, c, l);
    }
    if (view.setup and c.focus == 0) c.setFocus(c.preferredFocusWithin(form.panel.id()) orelse 0);
}

pub fn draw(view: *View, c: *ui.Context, l: Locale) void {
    const s = &view.launcher;
    if (s.query == null) {
        s.query = .init(c.gpa);
        s.query.?.max_bytes = 256;
    }
    const label = switch (s.mode) {
        .run => tr(l, "Find a task", "查找任务"),
        .debug => tr(l, "Find a debug task or debug command", "查找调试任务，或调试命令"),
        .attach => tr(l, "Select a process by executable name or PID", "按可执行文件名或 PID 查找要附加的进程"),
        .launch => unreachable,
    };
    const field = ui.textField(c, label, &s.query.?, .{ .key = "launcher-query", .placeholder = label, .report_navigation = true });
    if (s.focus_search) {
        s.focus_search = false;
        c.setFocus(field.id);
    }
    if (field.changed) s.cursor = 0;
    if (s.mode == .attach) if (s.attach_adapter) |adapter| {
        if (view.runtimeField(adapter)) |slot| {
            if (drawRuntime(c, l, adapter, slot, !s.allowed)) view.request = .pick_runtime;
            if (adapter == .node or adapter == .browser) drawNodeFields(view, c, l, true, adapter);
            if (view.attachSource() != null) drawBreakpoint(view, c, l);
        }
    };
    const can_submit = s.allowed and (s.mode != .attach or if (s.attach_adapter) |adapter|
        adapter.supports(.attach)
    else
        false);
    const text = std.mem.trim(u8, s.query.?.text(), " \t");
    const matches = c.alloc().alloc(usize, s.rows.len) catch @panic("launcher results");
    var len: usize = 0;
    for (s.rows, 0..) |row, i| {
        if (s.mode == .attach and s.attach_adapter == .browser and
            !std.ascii.startsWithIgnoreCase(row.title, "chrome.exe ") and
            !std.ascii.startsWithIgnoreCase(row.title, "msedge.exe ")) continue;
        if (!contains(row.title, text) and !contains(row.detail, text) and
            (view.hide_payloads or !contains(row.command_line orelse "", text))) continue;
        matches[len] = i;
        len += 1;
    }
    s.cursor = if (len == 0) 0 else @min(s.cursor, len - 1);
    if (field.navigation) |direction| if (len > 0) {
        s.cursor = switch (direction) {
            .up => (s.cursor + len - 1) % len,
            .down => (s.cursor + 1) % len,
        };
    };
    ui.divider(c);
    c.key("launcher-results-body");
    const body = ui.div(c).wFull().h(0).grow(1).clip();
    var focus_adapter = false;
    if (len > 0) {
        const viewport = c.rectOf(body.id());
        if (viewport == null) c.changed = true;
        const height = if (viewport) |rect| rect.h else 0;
        const row_height = c.text.lineHeight(.{ .size = c.theme.font_size }) + c.text.lineHeight(.{ .size = c.theme.font_size * 0.85 }) + 8;
        const reveal = if (field.navigation != null or field.changed) s.cursor else null;
        const list = ui.virtualListReveal(c, "launcher-results", len, row_height, height, reveal);
        for (matches[list.first..list.stop], list.first..) |at, i| {
            const row = s.rows[at];
            c.keyInt(at);
            const row_box = ui.div(c).row().wFull().h(row_height).shrink(0).itemsCenter().gap(4);
            c.key("launch");
            const box = ui.div(c).w(0).grow(1).h(row_height).px(8).py(4).rounded(c.theme.radius).clip();
            const hit = box.interact(.{ .name = row.title, .focusable = s.allowed, .cursor = if (s.allowed) .hand else .arrow });
            c.node(box.index).semantic = .{ .button = .{ .selected = i == s.cursor, .disabled = !s.allowed } };
            if (i == s.cursor or hit.hovered) _ = box.bg(c.theme.surface_hover);
            if (hit.focused) _ = box.border(c.theme.focus, c.theme.controls.focus_width);
            ui.text(c, row.title, .{ .truncate = true });
            const detail = if (view.hide_payloads) row.detail else row.command_line orelse row.detail;
            if (detail.len != 0) ui.text(c, detail, .{ .truncate = true, .size = c.theme.font_size * 0.85, .color = c.theme.muted });
            box.end();
            if (hit.clicked and s.allowed) {
                s.cursor = i;
                if (can_submit) s.choice = at else focus_adapter = true;
            }
            if (s.mode == .debug and row.browser_profile and s.allowed) profile_ui.actions(view, c, l, row.title, at);
            row_box.end();
        }
        list.end();
    }
    if (len == 0) ui.text(c, if (s.failed) tr(l, "Could not load entries. Check the configuration or workspace permissions.", "无法加载列表，请检查配置或工作区权限。") else if (s.query.?.text().len != 0) tr(l, "No matching entries", "没有匹配项") else switch (s.mode) {
        .run => tr(l, "No tasks defined in .autocode/tasks.json", "尚未在 .autocode/tasks.json 配置任务"),
        .debug => tr(l, "No debug configurations. Use Launch to set one up.", "暂无调试配置，可切换到「启动」设置。"),
        .attach => tr(l, "No accessible local executables", "没有可查询的本机 EXE 进程"),
        .launch => unreachable,
    }, .{ .wrap = true, .color = c.theme.muted });
    body.end();
    ui.divider(c);
    const footer = ui.div(c).row().wFull().itemsCenter().gap(c.theme.controls.gap).scrollX();
    defer footer.end();
    if (s.mode == .attach) {
        if (ui.button(c, tr(l, "Refresh processes", "刷新进程"), .{ .key = "refresh", .disabled = !s.allowed }).clicked) view.request = .refresh_processes;
    } else {
        const edit = if (s.mode == .debug) tr(l, "Edit in debug.json", "在 debug.json 中编辑") else tr(l, "Edit tasks.json", "编辑 tasks.json");
        if (ui.button(c, edit, .{ .key = "edit", .disabled = !s.allowed }).clicked or (s.allowed and c.focus == field.id and !field.composing and c.input.keyPressed(.enter, .{ .ctrl = true })))
            view.request = if (s.mode == .debug) .edit_scenarios else .edit_tasks;
        if (c.size.w >= 460) ui.text(c, "Ctrl+Enter", .{ .color = c.theme.muted });
    }
    ui.spacer(c);
    const action = switch (s.mode) {
        .run => tr(l, "Run task", "运行任务"),
        .attach => tr(l, "Attach to process", "附加到进程"),
        .debug => if (len > 0 and s.has_history and matches[s.cursor] == 0) tr(l, "Rerun", "重新运行") else tr(l, "Debug", "调试"),
        .launch => unreachable,
    };
    const enter = field.submitted and !c.input.keyPressed(.enter, .{ .ctrl = true });
    if ((ui.button(c, action, .{ .key = "confirm", .disabled = !can_submit or len == 0 }).clicked or enter) and can_submit and len > 0)
        s.choice = matches[s.cursor];
    if (len > 0 and can_submit and c.size.w >= 460 and s.mode != .attach) ui.text(c, "Enter", .{ .color = c.theme.muted });
    if (s.mode == .attach) {
        const label_text = tr(l, "Select Debugger", "选择调试器");
        const selection = adapterSelect(c, label_text, .attach, s.attach_adapter, !s.allowed);
        if (selection.picked) |adapter| s.attach_adapter = adapter;
        if (focus_adapter or (enter and s.allowed and len > 0 and !can_submit))
            c.setFocus(selection.id);
    }
    if (s.choice != null and view.request == null) view.request = .launcher_choice;
}

fn contains(text: []const u8, query: []const u8) bool {
    return std.ascii.findIgnoreCase(text, query) != null;
}

fn adapterSelect(c: *ui.Context, label: []const u8, comptime request: View.Adapter.Request, current: ?View.Adapter, disabled: bool) struct { id: ui.Id, picked: ?View.Adapter } {
    const adapters = comptime blk: {
        var filtered: []const View.Adapter = &.{};
        for (View.Adapter.registered) |adapter| {
            if (adapter.supports(request)) filtered = filtered ++ &[_]View.Adapter{adapter};
        }
        break :blk filtered;
    };
    const names = comptime blk: {
        var labels: [adapters.len][]const u8 = undefined;
        for (adapters, 0..) |adapter, i| labels[i] = adapter.label();
        break :blk labels;
    };
    const selected = for (adapters, 0..) |adapter, i| {
        if (current == adapter) break i;
    } else null;
    const selection = ui.select(c, label, &names, selected, .{
        .key = @tagName(request),
        .placeholder = label,
        .width = if (request == .attach) 148 else 200,
        .menu_width = if (request == .attach) 200 else null,
        .compact = request == .attach,
        .disabled = disabled,
    });
    return .{ .id = selection.id, .picked = if (selection.picked) |i| adapters[i] else null };
}

pub fn drawFields(self: *View, c: *ui.Context, l: Locale, status: ?[]const u8) void {
    if (status) |message| ui.text(c, message, .{ .wrap = true });
    if (self.breakpoint_store_failed) ui.text(c, tr(l, "Could not read or save the breakpoint.", "无法读取或保存断点。"), .{ .wrap = true, .color = c.theme.muted });
    const label = tr(l, "Choose debug adapter", "选择调试适配器");
    const selection = adapterSelect(c, label, .launch, self.adapter, !self.launcher.allowed);
    if (selection.picked) |adapter| {
        self.setAdapter(adapter);
        self.launcher.notice = null;
    }
    if (self.runtimeField(self.adapter)) |slot| {
        if (drawRuntime(c, l, self.adapter, slot, !self.eligible)) self.request = .pick_runtime;
        if (self.adapter == .node or self.adapter == .browser)
            drawNodeFields(self, c, l, false, self.adapter);
    }
    if (self.target == null) {
        self.target = .init(c.gpa);
        self.target.?.max_bytes = 4096;
        self.target.?.reject_nul = true;
    }
    if (self.adapter == .browser) {
        if (browseField(c, l, "browser-exe", tr(l, "Browser executable", "浏览器可执行文件"), "chrome.exe / msedge.exe", tr(l, "Browse for Chrome or Edge", "浏览 Chrome 或 Edge"), &self.target.?, !self.eligible)) self.request = .pick_target;
        if (self.source != null and self.launch_adapters.contains(.browser)) drawBreakpoint(self, c, l);
        return;
    }
    const target = tr(l, "Target path relative to workspace", "目标的工作区相对路径");
    if (browseField(c, l, "target", target, switch (self.adapter) {
        .python => self.source orelse "main.py",
        .node => "Compiled JavaScript (.js, .mjs, .cjs)",
        .dotnet => "bin/Debug/net8.0/app.dll",
        else => "app.exe",
    }, tr(l, "Browse for debug target", "浏览调试目标"), &self.target.?, !self.eligible)) self.request = .pick_target;
    if (self.cwd == null) {
        self.cwd = .init(c.gpa);
        self.cwd.?.max_bytes = 4096;
        self.cwd.?.reject_nul = true;
    }
    if (browseField(c, l, "cwd", tr(l, "Working directory", "工作目录"), tr(l, "Workspace root", "工作区根目录"), tr(l, "Browse for working directory", "浏览工作目录"), &self.cwd.?, !self.eligible)) self.request = .pick_cwd;
    _ = ui.checkbox(c, tr(l, "Stop on entry", "在入口暂停"), &self.stop_on_entry);
    drawBreakpoint(self, c, l);
    if (self.adapter != .llvm and self.adapter != .codelldb) return;
    const build_label = switch (self.build) {
        .none => tr(l, "Prelaunch build: None", "启动前构建：无"),
        .zig => "zig build",
        .cargo => "cargo build",
    };
    if (ui.button(c, build_label, .{ .key = "debugger-build", .accessible_name = tr(l, "Choose prelaunch build", "选择启动前构建") }).clicked) self.build = switch (self.build) {
        .none => .zig,
        .zig => .cargo,
        .cargo => .none,
    };
    if (self.adapter == .llvm) {
        const transport = if (self.tcp) tr(l, "Transport: Local TCP", "传输方式：本地 TCP") else tr(l, "Transport: Standard I/O", "传输方式：标准输入输出");
        if (ui.button(c, transport, .{ .key = "debugger-transport", .disabled = !self.eligible, .truncate = true }).clicked) self.tcp = !self.tcp;
    }
}

fn drawBreakpoint(view: *View, c: *ui.Context, l: Locale) void {
    if (view.line == null) {
        view.line = .init(c.gpa);
        view.line.?.max_bytes = 10;
        view.line.?.reject_nul = true;
    }
    const label = tr(l, "Breakpoint line (optional)", "断点行号（可选）");
    ui.text(c, label, .{ .wrap = true });
    _ = ui.textField(c, label, &view.line.?, .{ .key = "line" });
}

fn drawRuntime(c: *ui.Context, l: Locale, adapter: View.Adapter, slot: *?ui.EditBuffer, disabled: bool) bool {
    if (slot.* == null) {
        slot.* = .init(c.gpa);
        slot.*.?.max_bytes = 4096;
        slot.*.?.reject_nul = true;
    }
    const label = switch (adapter) {
        .python => tr(l, "Python interpreter path (optional)", "Python 解释器路径（可选）"),
        .dotnet => tr(l, "NetCoreDbg executable path (optional)", "NetCoreDbg 可执行文件路径（可选）"),
        .delve => tr(l, "Delve executable path (optional)", "Delve 可执行文件路径（可选）"),
        .node, .browser => tr(l, "Node.js executable path (optional)", "Node.js 可执行文件路径（可选）"),
        else => unreachable,
    };
    const hint = switch (adapter) {
        .python => tr(l, "python.exe on PATH (requires debugpy)", "PATH 中的 python.exe（需安装 debugpy）"),
        .dotnet => "netcoredbg.exe (PATH)",
        .delve => "dlv.exe (PATH)",
        .node, .browser => "node.exe (PATH)",
        else => unreachable,
    };
    const browse = switch (adapter) {
        .python => tr(l, "Browse for Python interpreter", "浏览 Python 解释器"),
        .dotnet => tr(l, "Browse for NetCoreDbg", "浏览 NetCoreDbg"),
        .delve => tr(l, "Browse for Delve", "浏览 Delve"),
        .node, .browser => tr(l, "Browse for Node.js", "浏览 Node.js"),
        else => unreachable,
    };
    return browseField(c, l, @tagName(adapter), label, hint, browse, &slot.*.?, disabled);
}

fn drawNodeFields(view: *View, c: *ui.Context, l: Locale, attach: bool, adapter: View.Adapter) void {
    if (view.node_adapter_script == null) {
        view.node_adapter_script = .init(c.gpa);
        view.node_adapter_script.?.max_bytes = 4096;
        view.node_adapter_script.?.reject_nul = true;
    }
    if (browseField(c, l, "node-adapter", tr(l, "js-debug entry script", "js-debug 入口脚本"), "dapDebugServer.js", tr(l, "Browse for js-debug", "浏览 js-debug"), &view.node_adapter_script.?, if (attach) !view.launcher.allowed else !view.eligible))
        view.request = .pick_node_adapter;
    if (!attach and adapter != .browser) return;
    const browser = adapter == .browser;
    if (browser) {
        if (view.browser_url == null) {
            view.browser_url = .init(c.gpa);
            view.browser_url.?.max_bytes = 2048;
            view.browser_url.?.reject_nul = true;
        }
        const url = tr(l, "Local page URL", "本机页面 URL");
        _ = ui.textField(c, url, &view.browser_url.?, .{ .key = "browser-url", .placeholder = "http://127.0.0.1:3000/" });
        if (!attach) drawServerTask(view, c, l);
    }
    if (!attach) return;
    const port = if (browser) &view.browser_port else &view.inspector_port;
    if (port.* == null) {
        port.* = .init(c.gpa);
        port.*.?.max_bytes = 5;
    }
    const row = ui.div(c).row().wFull().itemsCenter().gap(8);
    defer row.end();
    const label = if (browser) tr(l, "Browser debug port", "浏览器调试端口") else tr(l, "Local Inspector port", "本机 Inspector 端口");
    ui.text(c, label, .{});
    const field = ui.div(c).w(80);
    defer field.end();
    _ = ui.textField(c, label, &port.*.?, .{ .key = "inspector-port", .placeholder = if (browser) "9222" else "9229" });
}

fn drawServerTask(view: *View, c: *ui.Context, l: Locale) void {
    const state = &view.launcher;
    const label = tr(l, "Development server task", "开发服务器任务");
    ui.text(c, label, .{});
    if (profile_ui.serverSelect(c, l, label, state.server_tasks, state.server_task, null)) |i| {
        state.server_task = if (i > 0) i - 1 else null;
        state.notice = null;
    }
    if (state.failed) ui.text(c, tr(l, "Could not read tasks.json.", "无法读取 tasks.json。"), .{ .color = c.theme.muted });
    if (state.server_task != null) ui.text(c, tr(l, "Use http://127.0.0.1:<port>/ with the task’s fixed port.", "请在页面 URL 中填写 127.0.0.1 和任务监听的固定端口。"), .{ .wrap = true, .color = c.theme.muted });
    if (ui.button(c, tr(l, "Edit tasks.json", "编辑 tasks.json"), .{ .key = "server-edit-tasks", .disabled = !state.allowed }).clicked)
        view.request = .edit_tasks;
}

const browseField = profile_ui.browseField;
