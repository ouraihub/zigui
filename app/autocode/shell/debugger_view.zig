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
    pub fn drawDock(self: *State, c: *ui.Context, l: Locale) void {
        const content = ui.div(c).wFull().h(0).grow(1).scrollY().gap(c.theme.controls.gap);
        defer content.end();
        self.drawFields(c, l);
        self.drawActions(c, l);
        self.trace.draw(c, l);
    }

    fn drawFields(self: *State, c: *ui.Context, l: Locale) void {
        ui.text(c, self.status.label(l), .{ .wrap = true });
        if (self.breakpoint_store_failed) ui.text(c, tr(l, "Could not read or save the breakpoint.", "无法读取或保存断点。"), .{ .wrap = true, .color = c.theme.muted });
        if (self.approval) |details| {
            ui.text(c, details, .{ .wrap = true });
        } else if (!self.busy()) {
            if (self.source) |path| ui.text(c, path, .{ .wrap = true, .color = c.theme.muted });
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
    }

    fn drawActions(self: *State, c: *ui.Context, l: Locale) void {
        if (self.approval != null) {
            if (ui.button(c, tr(l, "Allow and launch once", "允许并启动一次"), .{ .key = "approve" }).clicked) self.request = .approve;
            if (ui.button(c, tr(l, "Deny", "拒绝"), .{ .key = "deny" }).clicked) self.request = .deny;
        } else if (self.busy()) {
            if (self.status == .breakpoint or self.status == .paused) {
                if (ui.button(c, tr(l, "Continue", "继续"), .{ .key = "continue" }).clicked) self.request = .continue_target;
                if (ui.button(c, tr(l, "Step Over", "单步跳过"), .{ .key = "step-over" }).clicked) self.request = .next;
                if (ui.button(c, tr(l, "Step Into", "单步进入"), .{ .key = "step-into" }).clicked) self.request = .step_in;
                if (ui.button(c, tr(l, "Step Out", "单步跳出"), .{ .key = "step-out" }).clicked) self.request = .step_out;
                if (!self.supports_granularity) ui.text(c, tr(l, "Stepping uses the adapter's default granularity.", "单步执行使用适配器的默认粒度。"), .{ .wrap = true, .color = c.theme.muted });
            }
            if (ui.button(c, tr(l, "Stop", "停止"), .{ .key = "stop" }).clicked) self.request = .stop;
        } else if (ui.button(c, tr(l, "Review launch", "审核启动"), .{ .key = "prepare", .disabled = !self.eligible }).clicked) {
            self.request = .prepare;
        }
    }

    fn busy(self: *const State) bool {
        return switch (self.status) {
            .preparing, .starting, .running, .breakpoint, .paused => true,
            else => false,
        };
    }
};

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
