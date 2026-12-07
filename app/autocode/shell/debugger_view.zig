//! User intent only. Drawing the debugger controls never starts a process.
const ui = @import("zigui_ui");
const Locale = @import("autocode_i18n").Locale;
const tr = @import("settings_content.zig").localized;
const launcher_ui = @import("debugger_launcher.zig");

pub const State = struct {
    open: bool = false,
    request: ?enum {
        prepare,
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
    } = null,
    status: Status = .idle,
    target: ?ui.EditBuffer = null,
    line: ?ui.EditBuffer = null,
    cwd: ?ui.EditBuffer = null,
    stop_on_entry: bool = false,
    python_executable: ?ui.EditBuffer = null,
    netcoredbg_executable: ?ui.EditBuffer = null,
    delve_executable: ?ui.EditBuffer = null,
    node_executable: ?ui.EditBuffer = null,
    node_adapter_script: ?ui.EditBuffer = null,
    inspector_port: ?ui.EditBuffer = null,
    browser_port: ?ui.EditBuffer = null,
    browser_url: ?ui.EditBuffer = null,
    /// Host-owned text from the current workspace/launch plan; cleared before release.
    source: ?[]const u8 = null,
    eligible: bool = false,
    deadline: ?u64 = null,
    tcp: bool = false,
    adapter: Adapter = .llvm,
    launch_adapters: Adapter.Set = .empty,
    preferred_adapter: ?Adapter = null,
    build: Build = .none,
    build_output: ?*const Inspection.Snapshot = null,
    build_in_terminal: bool = false,
    show_build: bool = true,
    icons: ?*ui.SvgCache = null,
    sessions: [max_sessions]Session = @splat(.{}),
    selected: ?usize = null,
    select: ?usize = null,
    can_rerun: bool = false,
    can_create: bool = true,
    picker: bool = false,
    picker_anchor: ui.Id = 0,
    launcher: launcher_ui.State = .{},
    supports_granularity: bool = false,
    trace: @import("debugger_trace_view.zig").State = .{},
    breakpoint_store_failed: bool = false,
    inspection: Inspection.Snapshot = .{},
    hide_payloads: bool = false,
    stopping: bool = false,
    setup: bool = false,
    take_terminal: bool = false,
    upper: enum { frames, breakpoints } = .frames,
    lower: enum { console, variables } = .console,
    expanded: bool = false,
    split: f32 = 0.5,

    pub const Inspection = @import("autocode_debugger_trace").inspection;
    const Action = enum { none, terminal, reveal_terminal };
    pub const Adapter = @import("debugger_adapter.zig").Adapter;
    pub const Build = enum { none, zig, cargo };
    pub const max_sessions = 4;
    pub const Session = struct {
        title: ?[]const u8 = null,
        status: Status = .idle,
    };

    pub const Status = enum {
        idle,
        restricted,
        no_source,
        disabled,
        invalid,
        preparing,
        building,
        build_failed,
        build_missing,
        adapter_missing,
        missing,
        changed,
        incompatible,
        unverified,
        starting,
        running,
        breakpoint,
        paused,
        stopped,
        ended,
        timed_out,
        tcp_timed_out,
        failed,
        docs_failed,
        picker_failed,
        invalid_target_selection,
        invalid_tool_selection,
        invalid_directory_selection,
        config_failed,
        attach_failed,
        detach_failed,

        fn label(self: Status, l: Locale) []const u8 {
            return switch (self) {
                .idle => tr(l, "Select a debug target and breakpoint line.", "请选择调试目标和断点行。"),
                .restricted => tr(l, "Open and trust a local workspace to debug.", "请打开并信任本地工作区后再调试。"),
                .no_source => tr(l, "Select a saved source file in a registered language.", "请选择已保存的已注册语言源文件。"),
                .disabled => tr(l, "This adapter is not selected in Debuggers for the language.", "此语言的「调试器」设置未选择该适配器。"),
                .invalid => tr(l, "Check the target path and breakpoint line.", "请检查目标路径和断点行。"),
                .preparing => tr(l, "Checking the adapter and target…", "正在检查调试适配器和目标…"),
                .building => tr(l, "Building debug target…", "正在构建调试目标…"),
                .build_failed => tr(l, "Error: Build failed", "错误：构建失败"),
                .build_missing => tr(l, "Build tool not found outside this workspace.", "未在工作区外找到构建工具。"),
                .adapter_missing => tr(l, "Debug adapter not found. Check its installation or executable path.", "未找到调试适配器，请检查安装或可执行文件路径。"),
                .missing => tr(l, "Target or runtime not found. Check the path and build compiled targets first.", "未找到目标或运行时。请检查路径，并先构建需要编译的目标。"),
                .changed => tr(l, "Workspace, adapter or target changed. Start a new session.", "工作区、适配器或目标已更改，请重新启动调试。"),
                .incompatible => tr(l, "The adapter does not support this DAP profile.", "此适配器不支持当前 DAP 配置。"),
                .unverified => tr(l, "Breakpoint not verified. Check the source line and debug symbols.", "断点未验证，请检查源码行与调试符号。"),
                .starting => tr(l, "Starting the debugger and setting the breakpoint…", "正在启动调试器并设置断点…"),
                .running => tr(l, "Running", "运行中"),
                .breakpoint => tr(l, "Breakpoint hit", "已命中断点"),
                .paused => tr(l, "Paused by the debugger", "调试器已暂停"),
                .stopped => tr(l, "Stopped", "已停止"),
                .ended => tr(l, "Debug target exited", "调试目标已退出"),
                .timed_out => tr(l, "The adapter did not respond in time.", "调试适配器响应超时。"),
                .tcp_timed_out => tr(l, "Could not connect to the local TCP adapter before the deadline.", "连接本地 TCP 调试适配器超时。"),
                .failed => tr(l, "The debugger could not start or the session failed.", "调试器无法启动或调试会话失败。"),
                .docs_failed => tr(l, "Could not open the debugger documentation.", "无法打开调试文档。"),
                .picker_failed => tr(l, "Could not open the file picker. Enter the path instead.", "无法打开文件选择器，可手动输入路径。"),
                .invalid_target_selection => tr(l, "Choose a supported target inside the workspace.", "请选择工作区内受支持的调试目标。"),
                .invalid_tool_selection => tr(l, "Choose an executable outside the workspace.", "请选择工作区外的可执行文件。"),
                .invalid_directory_selection => tr(l, "Choose a directory inside the workspace.", "请选择工作区内的目录。"),
                .config_failed => tr(l, "Could not use this configuration. Check the paths and settings in the JSON file.", "无法使用此配置，请检查 JSON 文件中的路径和设置。"),
                .attach_failed => tr(l, "The adapter could not attach. Check that the process is still running and accessible.", "调试器未能附加，请检查进程是否仍在运行且允许附加。"),
                .detach_failed => tr(l, "The adapter did not confirm detach. The process may still be attached.", "调试器未确认分离，进程可能仍处于附加状态。"),
            };
        }

        fn finished(self: Status) bool {
            return switch (self) {
                .missing, .adapter_missing, .build_missing, .build_failed, .changed, .incompatible, .unverified, .stopped, .ended, .timed_out, .tcp_timed_out, .failed, .attach_failed, .detach_failed => true,
                else => false,
            };
        }
    };

    /// Switch profiles without reusing a target for a different executable format.
    pub fn setAdapter(self: *State, adapter: Adapter) void {
        if (self.adapter == adapter) return;
        if (!(self.adapter.native() and adapter.native())) {
            if (self.target) |*target| target.setText("") catch {};
        }
        self.adapter = adapter;
        self.eligible = self.launch_adapters.contains(adapter);
    }

    /// Use the language's default when the compatible profiles or preference change.
    pub fn setLaunchChoices(self: *State, allowed: Adapter.Set, preferred: ?Adapter) void {
        const changed = !self.launch_adapters.eql(allowed) or self.preferred_adapter != preferred;
        self.launch_adapters = allowed;
        self.preferred_adapter = preferred;
        if (changed) if (preferred) |adapter| self.setAdapter(adapter);
        self.eligible = allowed.contains(self.adapter);
    }

    /// Returns the shared runtime field for launch or attach with a managed adapter.
    pub fn runtimeField(self: *State, adapter: Adapter) ?*?ui.EditBuffer {
        return switch (adapter) {
            .python => &self.python_executable,
            .dotnet => &self.netcoredbg_executable,
            .delve => &self.delve_executable,
            .node, .browser => &self.node_executable,
            else => null,
        };
    }

    /// The currently configured runtime, or empty to resolve the adapter on PATH.
    pub fn runtimeExecutable(self: *State, adapter: Adapter) []const u8 {
        const slot = self.runtimeField(adapter) orelse return "";
        return if (slot.*) |*field| @import("std").mem.trim(u8, field.text(), " \t") else "";
    }

    /// Source eligible for an optional breakpoint with the selected attach profile.
    pub fn attachSource(self: *const State) ?[]const u8 {
        const adapter = self.launcher.attach_adapter orelse return null;
        if (adapter == .browser and self.launch_adapters.contains(.node)) return self.source;
        return if (adapter != .llvm and adapter != .codelldb and self.launch_adapters.contains(adapter))
            self.source
        else
            null;
    }

    /// Resolve the runtime picker against the active dialog tab.
    pub fn runtimePickerAdapter(self: *const State) ?Adapter {
        if (!self.setup) return null;
        return switch (self.launcher.mode) {
            .attach => if (self.launcher.allowed) self.launcher.attach_adapter else null,
            .launch => if (self.eligible) self.adapter else null,
            else => null,
        };
    }

    /// Explicit js-debug entry point, supplied by the user rather than the workspace.
    pub fn nodeAdapterScript(self: *const State) []const u8 {
        return if (self.node_adapter_script) |*field| @import("std").mem.trim(u8, field.text(), " \t") else "";
    }

    /// Local Inspector or Chromium debugging port for the active attach profile.
    pub fn inspectorPort(self: *const State, adapter: Adapter) !u16 {
        const std = @import("std");
        const browser = adapter == .browser;
        const raw = if (if (browser) self.browser_port else self.inspector_port) |*field| field.text() else "";
        if (raw.len == 0) return if (browser) 9222 else 9229;
        for (raw) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidInput;
        const port = std.fmt.parseInt(u16, raw, 10) catch return error.InvalidInput;
        return if (port != 0) port else error.InvalidInput;
    }

    pub fn deinit(self: *State) void {
        if (self.target) |*buffer| buffer.deinit();
        if (self.line) |*buffer| buffer.deinit();
        if (self.cwd) |*buffer| buffer.deinit();
        if (self.python_executable) |*buffer| buffer.deinit();
        if (self.netcoredbg_executable) |*buffer| buffer.deinit();
        if (self.delve_executable) |*buffer| buffer.deinit();
        if (self.node_executable) |*buffer| buffer.deinit();
        if (self.node_adapter_script) |*buffer| buffer.deinit();
        if (self.inspector_port) |*buffer| buffer.deinit();
        if (self.browser_port) |*buffer| buffer.deinit();
        if (self.browser_url) |*buffer| buffer.deinit();
        if (self.launcher.query) |*buffer| buffer.deinit();
        self.* = .{};
    }

    /// Keep host timeout frames scheduled even when the dock is hidden.
    pub fn schedule(self: *const State, c: *ui.Context) void {
        if (self.deadline) |deadline| {
            const delay: u32 = @intCast(@min(15_000, @max(1, deadline -| c.time_ms)));
            c.frame_after_ms = @min(c.frame_after_ms orelse delay, delay);
        }
    }

    /// Draw in a bounded dock body; launch requests still require host approval.
    pub fn drawDock(self: *State, c: *ui.Context, l: Locale, height: f32, bottom: bool, terminal_open: bool) Action {
        const th = c.theme;
        const bar_h: f32 = 28;
        const compact = bottom and height < 150;
        const action = self.toolbar(c, l, bar_h, compact, terminal_open);
        if (!compact) self.sessionBar(c, l, 24);
        ui.divider(c);
        const footer = !compact and !terminal_open and (bottom or height >= 192);
        c.key("debugger-sections");
        const group = ui.div(c).wFull().h(0).grow(1).clip();
        if (bottom) _ = group.row();
        const room = if (bottom) (c.rectOf(group.id()) orelse ui.Rect{ .w = c.size.w }).w else @max(0, height - bar_h - 24 - th.controls.stroke - if (footer) bar_h else 0);
        if (bottom) c.node(group.index).built_width = room;
        const grip: f32 = 4;
        const available = @max(0, room - grip);
        const minimum = @min(available / 2, if (bottom) @as(f32, 130) else 30);
        const first = @import("std").math.clamp(available * self.split, minimum, available - minimum);
        const upper = ui.div(c).clip();
        _ = if (bottom) upper.hFull() else upper.wFull();
        _ = if (self.expanded) (if (bottom) upper.w(0).grow(1) else upper.h(0).grow(1)) else (if (bottom) upper.w(first).shrink(0) else upper.h(first).shrink(0));
        self.drawUpper(c, l, bar_h);
        upper.end();
        if (!self.expanded) {
            var extent = first;
            ui.splitter(c, "debugger-splitter", tr(l, "Resize debugger sections", "调整调试区大小"), &extent, .{
                .axis = if (bottom) .x else .y,
                .sign = 1,
                .min = minimum,
                .max = available - minimum,
                .grip = grip,
            });
            if (extent != first and available > 0) self.split = extent / available;
            const lower = if (bottom) ui.div(c).w(0).hFull().grow(1).clip() else ui.div(c).wFull().h(0).grow(1).clip();
            self.drawLower(c, l, bar_h);
            lower.end();
        }
        group.end();
        if (footer) {
            const row = strip(c, bar_h);
            defer row.end();
            if (ui.tabButton(c, "debugger-terminal", tr(l, "Terminal", "终端"), terminal_open).clicked) return .terminal;
        }
        return action;
    }

    fn toolbar(self: *State, c: *ui.Context, l: Locale, height: f32, compact: bool, terminal_open: bool) Action {
        const bar = strip(c, height);
        defer bar.end();
        const paused = (self.status == .breakpoint or self.status == .paused) and !self.stopping and !self.setup;
        const running = self.status == .running and !self.stopping and !self.setup;
        const configure = self.can_create and !self.setup;
        if (running) {
            if (tool(self, c, "debugger-pause", tr(l, "Pause", "暂停"), .minus, "debug_pause", false).clicked) self.request = .pause;
        } else if (tool(self, c, "debugger-resume", tr(l, "Continue", "继续"), .chevron_right, "debug_continue", !paused).clicked) self.request = .continue_target;
        if (tool(self, c, "step-over", tr(l, "Step Over", "单步跳过"), .undo, "debug_step_over", !paused).clicked) self.request = .next;
        if (tool(self, c, "step-into", tr(l, "Step Into", "单步进入"), .arrow_down, "debug_step_into", !paused).clicked) self.request = .step_in;
        if (tool(self, c, "step-out", tr(l, "Step Out", "单步跳出"), .arrow_up, "debug_step_out", !paused).clicked) self.request = .step_out;
        separator(c);
        if (tool(self, c, "debugger-restart", tr(l, "Restart", "重新启动"), .refresh, "rotate_ccw", !self.can_rerun).clicked) self.request = .rerun;
        if (tool(self, c, "debugger-stop", tr(l, "Stop", "停止"), .close, "power", !self.busy() or self.stopping).clicked) self.request = .stop;
        separator(c);
        {
            const history = ui.div(c).row().itemsCenter().shrink(0).rounded(4).border(c.theme.border, c.theme.controls.stroke);
            defer history.end();
            if (tool(self, c, "debugger-rerun", tr(l, "Rerun last session", "重新运行上次会话"), .undo, "history_rerun", !self.can_rerun).clicked) self.request = .rerun;
            separator(c);
            const picker = tool(self, c, "debugger-history", tr(l, "Debug session history", "调试会话历史"), .chevron_down, "chevron_down", self.selected == null);
            if (picker.clicked) self.openPicker(picker.id);
        }
        ui.spacer(c);
        if (tool(self, c, "debugger-setup", tr(l, "New Debug Session", "新建调试会话"), .plus, "plus", !configure).clicked) {
            self.launcher.reset(.debug);
            self.setup = true;
        }
        if (tool(self, c, "debugger-config", tr(l, "Edit debug.json", "编辑 debug.json"), .gear, "code", !configure or !self.launcher.allowed).clicked) self.request = .edit_scenarios;
        if (tool(self, c, "debugger-docs", tr(l, "Debugger documentation", "调试文档"), .file, "circle_help", false).clicked) self.request = .docs;
        if (tool(self, c, "debugger-dap", tr(l, "DAP Communications", "DAP 通信"), .file, "notepad", !self.trace.enabled).clicked) {
            self.lower = .console;
            self.trace.open = !self.trace.open;
            self.expanded = false;
        }
        if (compact and ui.iconButton(c, "debugger-terminal", tr(l, "Terminal", "终端"), .terminal, .{ .size = 23, .selected = terminal_open }).clicked) return .terminal;
        if (self.take_terminal) {
            self.take_terminal = false;
            return .reveal_terminal;
        }
        return .none;
    }

    fn sessionBar(self: *State, c: *ui.Context, l: Locale, height: f32) void {
        const row = strip(c, height);
        defer row.end();
        ui.spacer(c);
        const session = if (self.selected) |at| self.sessions[at] else Session{};
        const status = if (self.selected != null) session.status else self.status;
        const name = if (!self.hide_payloads) session.title orelse self.adapter.label() else tr(l, "Debug session", "调试会话");
        c.key("debugger-session");
        const chip = ui.div(c).row().itemsCenter().h(21).gap(5).px(5).shrink(1).rounded(4).clip().bg(c.theme.background);
        defer chip.end();
        const it = chip.interact(.{ .name = tr(l, "Switch debug session", "切换调试会话"), .focusable = self.selected != null });
        c.node(chip.index).semantic = .{ .button = .{ .disabled = self.selected == null } };
        if (it.focused) _ = chip.border(c.theme.focus, c.theme.controls.focus_width);
        if (it.clicked and self.selected != null) self.openPicker(it.id);
        const dot = ui.div(c).size(6, 6).shrink(0).rounded(3).bg(switch (status) {
            .running => c.theme.accent,
            .breakpoint, .paused, .building => c.theme.focus,
            .build_failed, .failed, .unverified, .incompatible, .adapter_missing => .hex(0xf38ba8),
            else => c.theme.muted,
        });
        dot.end();
        const label = ui.div(c).justifyCenter().shrink(1).clip();
        ui.text(c, c.alloc().dupe(u8, name) catch @panic("debug session label"), .{ .size = c.theme.font_size * 0.88, .truncate = true, .color = if (status.finished()) c.theme.muted else c.theme.text });
        if (status.finished()) ui.div(c).absolute(0, 8).size(c.text.width(name, c.theme.textStyle(.{ .size = c.theme.font_size * 0.88 })), 1).bg(c.theme.muted).end();
        label.end();
        if (self.selected != null) ui.iconColor(c, .chevrons, null, c.theme.muted);
    }

    fn openPicker(self: *State, anchor: ui.Id) void {
        self.picker_anchor = anchor;
        self.picker = !self.picker;
    }

    fn drawUpper(self: *State, c: *ui.Context, l: Locale, height: f32) void {
        {
            const bar = strip(c, height);
            defer bar.end();
            if (ui.tabButton(c, "debugger-frames", tr(l, "Stack Frames", "堆栈帧"), self.upper == .frames).clicked) self.upper = .frames;
            if (ui.tabButton(c, "debugger-breakpoints", tr(l, "Breakpoints", "断点"), self.upper == .breakpoints).clicked) self.upper = .breakpoints;
            ui.spacer(c);
            if (ui.iconButton(c, "debugger-expand", if (self.expanded) tr(l, "Restore debugger sections", "还原调试区") else tr(l, "Expand stack section", "展开堆栈区"), if (self.expanded) .shrink_pane else .expand_pane, .{ .size = 23 }).clicked) self.expanded = !self.expanded;
        }
        ui.divider(c);
        const body = section(c);
        defer body.end();
        if (self.upper == .breakpoints) {
            const line = if (self.line) |*buffer| buffer.text() else "";
            if (self.source) |source| {
                if (line.len != 0) ui.textf(c, .{ .truncate = true }, "{s}:{s}", .{ source, line }) else muted(c, tr(l, "No breakpoint set for this file.", "当前文件未设置断点。"));
            } else muted(c, tr(l, "Select a saved source file to set a breakpoint.", "选择已保存的源文件以设置断点。"));
            if (self.breakpoint_store_failed) muted(c, tr(l, "Could not read or save the breakpoint.", "无法读取或保存断点。"));
            if (self.can_create and ui.button(c, tr(l, "Configure breakpoint…", "配置断点…"), .{ .truncate = true }).clicked) {
                self.launcher.reset(.launch);
                self.setup = true;
            }
            return;
        }
        if (self.status.finished() and self.inspection.frame_count == 0) return;
        if (self.hide_payloads and self.inspection.thread != null) return muted(c, tr(l, "Debug details hidden by privacy settings.", "隐私设置已隐藏调试详情。"));
        if (self.inspection.thread) |thread| ui.textf(c, .{ .color = c.theme.muted, .truncate = true }, "{s} {d}", .{ tr(l, "Thread", "线程"), thread });
        if (self.inspection.frame_count == 0) return muted(c, switch (self.inspection.stack) {
            .idle => tr(l, "Stack frames appear when the target stops.", "目标暂停后显示堆栈帧。"),
            .loading => tr(l, "Reading stack frames…", "正在读取堆栈帧…"),
            .ready => tr(l, "No stack frames returned.", "适配器未返回堆栈帧。"),
            .unavailable => tr(l, "Stack frames unavailable.", "无法读取堆栈帧。"),
        });
        for (self.inspection.frames[0..self.inspection.frame_count]) |*frame| {
            ui.text(c, frame.name.text(), .{ .truncate = true });
            if (frame.source.len > 0) {
                if (frame.line) |line| ui.textf(c, .{ .truncate = true, .color = c.theme.muted }, "{s}:{d}", .{ frame.source.text(), line }) else ui.text(c, frame.source.text(), .{ .truncate = true, .color = c.theme.muted });
            }
        }
    }

    fn drawLower(self: *State, c: *ui.Context, l: Locale, height: f32) void {
        {
            const bar = strip(c, height);
            defer bar.end();
            if (ui.tabButton(c, "debugger-console", tr(l, "Console", "控制台"), self.lower == .console).clicked) self.lower = .console;
            if (ui.tabButton(c, "debugger-variables", tr(l, "Variables", "变量"), self.lower == .variables).clicked) self.lower = .variables;
        }
        ui.divider(c);
        const body = section(c);
        defer body.end();
        if (self.lower == .variables) {
            if (self.hide_payloads and self.inspection.thread != null) return muted(c, tr(l, "Debug details hidden by privacy settings.", "隐私设置已隐藏调试详情。"));
            if (self.inspection.variable_count == 0) return muted(c, switch (self.inspection.locals) {
                .idle => tr(l, "Local variables appear when the target stops.", "目标暂停后显示局部变量。"),
                .loading => tr(l, "Reading local variables…", "正在读取局部变量…"),
                .ready => tr(l, "No local variables returned.", "适配器未返回局部变量。"),
                .unavailable => tr(l, "Local variables unavailable.", "无法读取局部变量。"),
            });
            for (self.inspection.variables[0..self.inspection.variable_count]) |*variable|
                ui.textf(c, .{ .mono = true, .truncate = true }, "{s} = {s}", .{ variable.name.text(), variable.value.text() });
            return;
        }
        ui.text(c, if (self.stopping) tr(l, "Stopping…", "正在停止…") else self.status.label(l), .{ .wrap = true });
        if ((self.status == .paused or self.status == .breakpoint) and !self.supports_granularity) muted(c, tr(l, "Stepping uses the adapter’s default granularity.", "单步执行使用适配器的默认粒度。"));
        if (!self.build_in_terminal) if (self.build_output) |output| self.drawBuildOutput(c, l, output);
        if (self.hide_payloads and self.inspection.console_count != 0) muted(c, tr(l, "Output hidden by privacy settings.", "隐私设置已隐藏调试输出。"));
        if (!self.hide_payloads) for (self.inspection.console[0..self.inspection.console_count]) |*line|
            ui.text(c, line.text(), .{ .mono = true, .wrap = true });
        self.trace.drawEntries(c, l);
    }

    pub fn drawBuildOutput(self: *const State, c: *ui.Context, l: Locale, output: *const Inspection.Snapshot) void {
        if (self.hide_payloads) return muted(c, tr(l, "Build output hidden by privacy settings.", "隐私设置已隐藏构建输出。"));
        for (output.console[0..output.console_count]) |*line|
            ui.text(c, c.alloc().dupe(u8, line.text()) catch @panic("build output"), .{ .mono = true, .wrap = true });
    }

    pub fn drawDialogs(self: *State, c: *ui.Context, l: Locale) void {
        if (!self.open) self.setup = false;
        if (!self.open or self.setup) self.picker = false;
        if (ui.menuAboveEnd(c, "debugger-session-picker", &self.picker, self.picker_anchor, .{ .w = 300, .h = 24 + 38 * @as(f32, @floatFromInt(max_sessions)) })) |menu| {
            defer menu.end();
            menu.setName(tr(l, "Debug sessions", "调试会话"));
            for (self.sessions, 0..) |session, at| {
                const title = session.title orelse continue;
                const label = c.alloc().print("{d} · {s}", .{ at + 1, if (self.hide_payloads) session.status.label(l) else title }) catch @panic("debug session title");
                c.keyInt(at);
                if (ui.button(c, label, .{ .selected = self.selected == at, .truncate = true }).clicked) {
                    self.select = at;
                    menu.dismiss();
                }
            }
        }
        const notice = if (self.launcher.notice) |status| status.label(l) else null;
        launcher_ui.dialog(self, c, l, notice, self.status.label(l));
    }

    fn busy(self: *const State) bool {
        return switch (self.status) {
            .preparing, .building, .starting, .running, .breakpoint, .paused => true,
            else => false,
        };
    }
};

fn tool(self: *State, c: *ui.Context, key: []const u8, name: []const u8, fallback: ui.Icon, comptime glyph: []const u8, disabled: bool) ui.IconButtonResponse {
    const button = ui.iconButton(c, key, name, fallback, .{
        .size = 22,
        .icon_size = 15,
        .disabled = disabled,
        .svg = if (self.icons) |cache| .{ .cache = cache, .source = @embedFile("activity_icons/" ++ glyph ++ ".svg") } else null,
    });
    if (!disabled and !self.picker and !self.setup) ui.tooltip(c, button.id, name);
    return button;
}

fn separator(c: *ui.Context) void {
    ui.div(c).size(c.theme.controls.stroke, 15).shrink(0).bg(c.theme.border).end();
}
fn strip(c: *ui.Context, height: f32) ui.Div {
    const th = c.theme;
    return ui.div(c).row().wFull().h(height).shrink(0).px(4).gap(1).itemsCenter().scrollX().bg(th.title_background orelse th.surface);
}

fn section(c: *ui.Context) ui.Div {
    return ui.div(c).wFull().h(0).grow(1).p(c.theme.controls.inset * 2).gap(c.theme.controls.inset).scrollY().clip();
}

fn muted(c: *ui.Context, text: []const u8) void {
    ui.text(c, text, .{ .wrap = true, .color = c.theme.muted });
}

test {
    _ = @import("debugger_view_test.zig");
}
