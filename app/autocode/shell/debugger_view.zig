//! User intent only. Drawing the debugger controls never starts a process.
const ui = @import("zigui_ui");
const Locale = @import("autocode_i18n").Locale;
const tr = @import("settings_content.zig").localized;

pub const State = struct {
    open: bool = false,
    request: ?enum { prepare, approve, deny, continue_target, next, step_in, step_out, stop } = null,
    status: Status = .idle,
    target: ?ui.EditBuffer = null,
    line: ?ui.EditBuffer = null,
    /// Host-owned text from the current workspace/launch plan; cleared before release.
    source: ?[]const u8 = null,
    approval: ?[]const u8 = null,
    eligible: bool = false,
    deadline: ?u64 = null,
    tcp: bool = false,
    supports_granularity: bool = false,
    trace: @import("debugger_trace_view.zig").State = .{},
    breakpoint_store_failed: bool = false,
    inspection: Inspection.Snapshot = .{},
    hide_payloads: bool = false,
    stopping: bool = false,
    setup: bool = false,
    upper: enum { frames, breakpoints } = .frames,
    lower: enum { console, variables } = .console,
    expanded: bool = false,
    split: f32 = 0.5,

    pub const Inspection = @import("autocode_debugger_trace").inspection;
    const Action = enum { none, settings, terminal };

    pub const Status = enum {
        idle,
        restricted,
        no_source,
        disabled,
        invalid,
        preparing,
        approval,
        denied,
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

        fn label(self: Status, l: Locale) []const u8 {
            return switch (self) {
                .idle => tr(l, "LLDB DAP · Native executable with debug symbols", "LLDB DAP · 带调试符号的本机程序"),
                .restricted => tr(l, "Open and trust a local workspace to debug.", "请打开并信任本地工作区后再调试。"),
                .no_source => tr(l, "Select a saved source file in a registered language.", "请选择已保存的已注册语言源文件。"),
                .disabled => tr(l, "LLDB DAP is not selected in Debuggers for this language.", "此语言的「调试器」设置未选择 LLDB DAP。"),
                .invalid => tr(l, "Enter a workspace-relative .exe and a valid source line.", "请输入工作区相对路径的 .exe 文件以及有效的源代码行号。"),
                .preparing => tr(l, "Checking the adapter and executable…", "正在检查调试适配器和可执行文件…"),
                .approval => tr(l, "Approve these exact executables for one run as the current user. This is not a sandbox.", "允许以下指定程序以当前用户身份运行一次。此功能不提供沙箱。"),
                .denied => tr(l, "Launch denied. Nothing was started.", "已拒绝启动。未运行任何程序。"),
                .missing => tr(l, "Executable not found. Install LLVM lldb-dap on PATH and build the target first.", "未找到可执行文件。请先在 PATH 中安装 LLVM lldb-dap 并构建目标。"),
                .changed => tr(l, "Workspace or executable changed. Review a new launch before continuing.", "工作区或可执行文件已更改。请重新审核启动。"),
                .incompatible => tr(l, "The adapter does not support this LLDB DAP profile.", "此适配器不支持当前 LLDB DAP 配置。"),
                .unverified => tr(l, "LLDB could not verify the breakpoint. Check the source line and build with debug symbols.", "LLDB 无法验证断点。请检查行号，并使用调试符号构建。"),
                .starting => tr(l, "Starting LLDB and setting the breakpoint…", "正在启动 LLDB 并设置断点…"),
                .running => tr(l, "Running", "运行中"),
                .breakpoint => tr(l, "Breakpoint hit", "已命中断点"),
                .paused => tr(l, "Paused by the debugger", "调试器已暂停"),
                .stopped => tr(l, "Stopped", "已停止"),
                .ended => tr(l, "Debug target exited", "调试目标已退出"),
                .timed_out => tr(l, "The adapter did not respond in time.", "调试适配器响应超时。"),
                .tcp_timed_out => tr(l, "Could not connect to the local TCP adapter before the deadline.", "连接本地 TCP 调试适配器超时。"),
                .failed => tr(l, "The debugger could not start or the session failed.", "调试器无法启动或调试会话失败。"),
            };
        }
    };

    pub fn deinit(self: *State) void {
        if (self.target) |*buffer| buffer.deinit();
        if (self.line) |*buffer| buffer.deinit();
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
        if (!compact) {
            const session = strip(c, bar_h);
            defer session.end();
            const dot = ui.div(c).size(6, 6).shrink(0).rounded(3).bg(switch (self.status) {
                .running => th.accent,
                .breakpoint, .paused, .approval => th.focus,
                else => th.muted,
            });
            dot.end();
            const target = if (self.target) |*buffer| buffer.text() else "";
            if (target.len == 0) ui.text(c, "LLDB DAP", .{}) else ui.textf(c, .{ .truncate = true }, "{s} (LLDB DAP)", .{target});
        }
        ui.divider(c);
        const footer = !compact and (bottom or height >= 192);
        c.key("debugger-sections");
        const group = ui.div(c).wFull().h(0).grow(1).clip();
        if (bottom) _ = group.row();
        const room = if (bottom) (c.rectOf(group.id()) orelse ui.Rect{ .w = c.size.w }).w else @max(0, height - 2 * bar_h - th.controls.stroke - if (footer) bar_h else 0);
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
                .axis = if (bottom) .x else .y, .sign = 1, .min = minimum, .max = available - minimum, .grip = grip,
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
        const paused = (self.status == .breakpoint or self.status == .paused) and !self.stopping;
        const configure = !self.busy() and self.approval == null and !self.setup;
        const size: f32 = 23;
        const resume_name = if (paused) tr(l, "Continue", "继续") else tr(l, "Review launch", "审核启动");
        if (ui.iconButton(c, "debugger-resume", resume_name, .chevron_right, .{ .size = size, .disabled = !paused and (!configure or !self.eligible) }).clicked) {
            if (paused) self.request = .continue_target else self.setup = true;
        }
        if (ui.iconButton(c, "step-over", tr(l, "Step Over", "单步跳过"), .undo, .{ .size = size, .disabled = !paused }).clicked) self.request = .next;
        if (ui.iconButton(c, "step-into", tr(l, "Step Into", "单步进入"), .arrow_down, .{ .size = size, .disabled = !paused }).clicked) self.request = .step_in;
        if (ui.iconButton(c, "step-out", tr(l, "Step Out", "单步跳出"), .arrow_up, .{ .size = size, .disabled = !paused }).clicked) self.request = .step_out;
        if (ui.iconButton(c, "debugger-stop", tr(l, "Stop", "停止"), .close, .{ .size = size, .disabled = !self.busy() or self.stopping }).clicked) self.request = .stop;
        ui.spacer(c);
        if (ui.iconButton(c, "debugger-setup", tr(l, "New Debug Session", "新建调试会话"), .plus, .{ .size = size, .disabled = !configure }).clicked) self.setup = true;
        if (ui.iconButton(c, "debugger-settings", tr(l, "Debugger Settings", "调试器设置"), .gear, .{ .size = size }).clicked) return .settings;
        if (self.trace.enabled and ui.iconButton(c, "debugger-dap", tr(l, "DAP Communications", "DAP 通信"), .file, .{ .size = size, .selected = self.trace.open }).clicked) {
            self.lower = .console;
            self.trace.open = !self.trace.open;
            self.expanded = false;
        }
        if (compact and ui.iconButton(c, "debugger-terminal", tr(l, "Terminal", "终端"), .terminal, .{ .size = size, .selected = terminal_open }).clicked) return .terminal;
        return .none;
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
            if (!self.busy() and self.approval == null and ui.button(c, tr(l, "Configure breakpoint…", "配置断点…"), .{ .truncate = true }).clicked) self.setup = true;
            return;
        }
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
                if (frame.line) |line| ui.textf(c, .{ .truncate = true, .color = c.theme.muted }, "{s}:{d}", .{ frame.source.text(), line }) else
                    ui.text(c, frame.source.text(), .{ .truncate = true, .color = c.theme.muted });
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
        if (self.hide_payloads and self.inspection.console_count != 0) muted(c, tr(l, "Output hidden by privacy settings.", "隐私设置已隐藏调试输出。"));
        if (!self.hide_payloads) for (self.inspection.console[0..self.inspection.console_count]) |*line|
            ui.text(c, line.text(), .{ .mono = true, .wrap = true });
        self.trace.drawEntries(c, l);
    }

    pub fn drawDialogs(self: *State, c: *ui.Context, l: Locale) void {
        if (!self.open) self.setup = false;
        if (ui.dialog(c, "debugger-setup-dialog", &self.setup, .{ .w = 460, .h = 335 })) |form| {
            defer form.end();
            form.setName(tr(l, "New Debug Session", "新建调试会话"));
            const fields = ui.div(c).wFull().h(0).grow(1).gap(c.theme.controls.gap).scrollY();
            self.drawFields(c, l);
            fields.end();
            if (ui.button(c, tr(l, "Review launch", "审核启动"), .{ .key = "prepare", .disabled = !self.eligible }).clicked) {
                self.lower = .console;
                self.expanded = false;
                self.request = .prepare;
                form.dismiss();
            }
            if (self.setup and c.focus == 0) c.setFocus(c.preferredFocusWithin(form.panel.id()) orelse 0);
        }
        var reviewing = self.open and self.approval != null and self.request != .approve and self.request != .deny;
        const was_reviewing = reviewing;
        if (ui.dialog(c, "debugger-approval-dialog", &reviewing, .{ .w = 640, .h = 440 })) |form| {
            defer form.end();
            form.setName(tr(l, "Review debug launch", "审核调试启动"));
            ui.text(c, Status.approval.label(l), .{ .wrap = true });
            const details = ui.div(c).wFull().h(0).grow(1).scrollY();
            ui.text(c, c.alloc().dupe(u8, self.approval.?) catch @panic("Debugger approval"), .{ .wrap = true });
            details.end();
            const buttons = ui.div(c).row().wFull().gap(c.theme.controls.gap).scrollX();
            if (ui.button(c, tr(l, "Deny", "拒绝"), .{ .key = "deny" }).clicked) self.request = .deny;
            if (ui.button(c, tr(l, "Allow and launch once", "允许并启动一次"), .{ .key = "approve" }).clicked) self.request = .approve;
            buttons.end();
            if (self.request != null) form.dismiss() else if (c.focus == 0) c.setFocus(c.preferredFocusWithin(buttons.id()) orelse 0);
        }
        if (was_reviewing and !reviewing and self.request == null) self.request = .deny;
    }

    fn drawFields(self: *State, c: *ui.Context, l: Locale) void {
        ui.text(c, self.status.label(l), .{ .wrap = true });
        if (self.breakpoint_store_failed) ui.text(c, tr(l, "Could not read or save the breakpoint.", "无法读取或保存断点。"), .{ .wrap = true, .color = c.theme.muted });
        if (self.source) |path| muted(c, path);
        if (self.target == null) {
            self.target = .init(c.gpa);
            self.target.?.max_bytes = 4096;
            self.target.?.reject_nul = true;
        }
        if (self.line == null) {
            self.line = .init(c.gpa);
            self.line.?.max_bytes = 10;
            self.line.?.reject_nul = true;
        }
        const target = tr(l, "Target path relative to workspace", "目标的工作区相对路径");
        const line = tr(l, "Breakpoint line (1-based)", "断点行号（从 1 开始）");
        ui.text(c, target, .{ .wrap = true });
        _ = ui.textField(c, target, &self.target.?, .{ .key = "target", .placeholder = "app.exe" });
        ui.text(c, line, .{ .wrap = true });
        _ = ui.textField(c, line, &self.line.?, .{ .key = "line" });
        const transport = if (self.tcp) tr(l, "Transport: Local TCP", "传输方式：本地 TCP") else tr(l, "Transport: Standard I/O", "传输方式：标准输入输出");
        if (ui.button(c, transport, .{ .key = "debugger-transport", .disabled = !self.eligible, .truncate = true }).clicked) self.tcp = !self.tcp;
    }

    fn busy(self: *const State) bool {
        return switch (self.status) {
            .preparing, .starting, .running, .breakpoint, .paused => true,
            else => false,
        };
    }
};

fn strip(c: *ui.Context, height: f32) ui.Div {
    const th = c.theme;
    return ui.div(c).row().wFull().h(height).shrink(0).px(4).gap(2).itemsCenter().scrollX().bg(th.title_background orelse th.surface);
}

fn section(c: *ui.Context) ui.Div {
    return ui.div(c).wFull().h(0).grow(1).p(c.theme.controls.inset * 2).gap(c.theme.controls.inset).scrollY().clip();
}

fn muted(c: *ui.Context, text: []const u8) void {
    ui.text(c, text, .{ .wrap = true, .color = c.theme.muted });
}

test "debugger deadline schedules a frame with no visible panel" {
    const t = @import("std").testing;
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 300, .h = 200 } });
    defer tester.deinit();
    const state: State = .{ .deadline = 120 };
    tester.ctx.time_ms = 100;
    state.schedule(&tester.ctx);
    try t.expectEqual(@as(?u32, 20), tester.ctx.frame_after_ms);
    tester.ctx.time_ms = 121;
    state.schedule(&tester.ctx);
    try t.expectEqual(@as(?u32, 1), tester.ctx.frame_after_ms);
}

test "debugger panel keeps launch review explicit and hides stale or private inspection" {
    const t = @import("std").testing;
    const Harness = struct {
        state: State = .{ .open = true, .eligible = true },

        fn draw(self: *@This(), c: *ui.Context) void {
            _ = self.state.drawDock(c, .en, c.size.h, false, false);
            self.state.drawDialogs(c, .en);
        }
    };
    var scene: Harness = .{};
    defer scene.state.deinit();
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 320, .h = 600 } });
    defer tester.deinit();
    const view = ui.View.init(&scene, Harness.draw);
    tester.frame(view);
    try tester.click("New Debug Session");
    try t.expect(scene.state.request == null);
    try tester.expectText("Target path relative to workspace");
    tester.key(.escape, .{});
    scene.state.approval = "Adapter and executable checksums";
    scene.state.status = .approval;
    tester.frame(view);
    tester.key(.escape, .{});
    try t.expect(scene.state.request == .deny);
    scene.state.approval = null;
    scene.state.request = null;
    scene.state.status = .breakpoint;
    scene.state.inspection.thread = 5;
    scene.state.inspection.variables[0] = .{};
    scene.state.inspection.variables[0].name.set("counter");
    scene.state.inspection.variables[0].value.set("4");
    scene.state.inspection.variable_count = 1;
    tester.frame(view);
    try tester.click("Variables");
    try tester.expectText("counter = 4");
    scene.state.hide_payloads = true;
    tester.frame(view);
    try t.expect(!tester.has("counter = 4"));
    scene.state.hide_payloads = false;
    scene.state.inspection.clearStopped();
    scene.state.status = .running;
    tester.frame(view);
    try t.expect(!tester.has("counter = 4"));
}
