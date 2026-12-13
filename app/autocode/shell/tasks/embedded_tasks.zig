//! Embedded build dialog. The host owns preparation, approval validation, and execution.
const std = @import("std");
const ui = @import("zigui_ui");
const Locale = @import("autocode_i18n").Locale;

pub const Tool = enum { platformio, keil };
pub const Operation = enum { build, rebuild, flash };
pub const Phase = enum { checking, approval, running, succeeded, warnings, failed, canceled };
pub const Request = enum { pick_tool, pick_project, review, rebuild, flash, approve, cancel };

/// Strings are borrowed from the host for the frame.
pub const Snapshot = struct {
    operation: Operation = .build,
    phase: Phase = .checking,
    details: []const u8 = "",
    output: []const u8 = "",
    failure: []const u8 = "",
    exit_code: ?u32 = null,
};

pub const State = struct {
    open: bool = false,
    allowed: bool = false,
    keil_enabled: bool = false,
    tool: Tool = .platformio,
    request: ?Request = null,
    executable: ?ui.EditBuffer = null,
    project: ?ui.EditBuffer = null,
    target: ?ui.EditBuffer = null,
    snapshot: ?Snapshot = null,
    notice: ?[]const u8 = null,
    copy_failed: bool = false,

    pub fn deinit(self: *State) void {
        self.clearFields();
        self.* = .{};
    }

    fn clearFields(self: *State) void {
        for ([_]*?ui.EditBuffer{ &self.executable, &self.project, &self.target }) |slot| {
            if (slot.*) |*value| value.deinit();
            slot.* = null;
        }
    }

    pub fn draw(self: *State, c: *ui.Context, l: Locale) void {
        const size: ui.Size = .{
            .w = @min(c.size.w, 660),
            .h = @min(c.size.h, 620),
        };
        const dialog = ui.fixedDialog(c, "embedded-tasks", &self.open, size) orelse {
            self.copy_failed = false;
            return;
        };
        defer dialog.end();
        const title = l.text(.embedded_tasks);
        dialog.setName(title);
        ui.text(c, title, .{ .weight = .semibold });

        const phase = if (self.snapshot) |snap| snap.phase else null;
        const flashing = if (self.snapshot) |snap| snap.operation == .flash else false;
        const active = phase == .checking or phase == .approval or phase == .running;
        const gap = c.theme.controls.gap;
        {
            c.key(if (active) "task-body" else "form-body");
            const body = ui.div(c).wFull().h(0).grow(1).scrollY().gap(gap);
            defer body.end();
            if (self.snapshot) |snap| {
                ui.text(c, phaseLabel(l, snap.phase, flashing), .{ .weight = .semibold, .wrap = true });
                if (snap.exit_code) |code|
                    ui.textf(c, .{ .wrap = true }, "{s}: {d}", .{ tr(l, "Exit code", "退出代码"), code });
                if (snap.failure.len != 0) ui.text(c, snap.failure, .{ .wrap = true });
            }
            if (self.notice) |notice| ui.text(c, notice, .{ .wrap = true });
            if (!self.allowed) note(c, tr(l, "Embedded builds require an open, trusted local project.", "嵌入式构建要求打开并信任本地项目。"));
            if (self.tool == .keil and !self.keil_enabled)
                note(c, tr(l, "Install and enable Keil Task for Autocode to build Keil projects. A local µVision installation is also required.", "请安装并启用 Keil Task for Autocode，并在本机安装 µVision，才能构建 Keil 工程。"));
            if (!active) self.drawForm(c, l);
            if (phase == .approval) {
                note(c, if (flashing)
                    tr(l, "Check the project, target and connected probe. Keil will write the target's firmware to the board. Build first if the firmware is out of date.", "请核对工程、目标和已连接的探针。Keil 会将该目标的固件写入板卡；若固件不是最新版，请先构建。")
                else
                    tr(l, "Check the command before approving. Build scripts run with your permissions, without a sandbox.", "批准前请核对命令。构建脚本将以你的权限运行，不受沙箱限制。"));
            }
            if (active) note(c, tr(l, "Closing this dialog does not stop a running task. Reopen it to see the log or cancel.", "关闭对话框不会停止正在运行的任务。重新打开即可查看日志或取消任务。"));
            if (flashing and phase == .running) note(c, tr(l, "Do not disconnect the board or probe. Interrupting may leave the firmware incomplete.", "请勿断开板卡或探针。中断可能导致固件写入不完整。"));
            if (self.snapshot) |snap| {
                if (active and snap.details.len != 0) ui.text(c, snap.details, .{ .mono = true, .wrap = true });
                if (snap.output.len != 0) self.drawLog(c, l, snap.output, flashing);
            }
        }

        const eligible = self.allowed and (self.tool != .keil or self.keil_enabled);
        const actions = ui.div(c).row().wFull().shrink(0).scrollX().gap(gap);
        defer actions.end();
        if (active) {
            const cancel = if (flashing and phase == .running) tr(l, "Interrupt Flash", "中断烧录") else tr(l, "Cancel Task", "取消任务");
            if (ui.button(c, cancel, .{ .key = "cancel" }).clicked) self.request = .cancel;
            const approve = if (flashing) tr(l, "Confirm Flash", "确认烧录") else tr(l, "Approve and Build", "批准并构建");
            if (phase == .approval and ui.button(c, approve, .{
                .key = "approve",
                .variant = .primary,
                .disabled = !eligible or self.snapshot.?.details.len == 0,
            }).clicked) self.request = .approve;
        } else {
            const ready = eligible and (self.tool == .platformio or
                (filled(&self.executable) and filled(&self.project)));
            if (ui.button(c, tr(l, "Review Build", "审核构建"), .{
                .key = "review",
                .variant = .primary,
                .disabled = !ready,
            }).clicked) self.request = .review;
            if (self.tool == .keil and self.keil_enabled and ui.button(c, tr(l, "Review Rebuild", "审核重新构建"), .{
                .key = "rebuild",
                .disabled = !ready,
            }).clicked) self.request = .rebuild;
            if (self.tool == .keil and self.keil_enabled) {
                const review = ui.button(c, tr(l, "Review Flash", "审核烧录"), .{
                    .key = "flash",
                    .disabled = !ready or !filled(&self.target),
                });
                if (review.clicked) self.request = .flash;
            }
        }
        if (ui.button(c, tr(l, "Close", "关闭"), .{ .key = "close", .variant = .ghost }).clicked) {
            dialog.dismiss();
        } else if (!c.hasNode(c.focus)) c.setFocus(c.preferredFocusWithin(dialog.panel.id()) orelse 0);
    }

    fn drawForm(self: *State, c: *ui.Context, l: Locale) void {
        {
            const row = ui.div(c).row().wFull().itemsCenter().gap(c.theme.controls.gap);
            defer row.end();
            for ([_]Tool{ .platformio, .keil }) |tool| {
                const label = if (tool == .platformio) "PlatformIO" else "Keil µVision";
                if (ui.button(c, label, .{
                    .selected = self.tool == tool,
                    .variant = if (self.tool == tool) .primary else .secondary,
                }).clicked and self.tool != tool) {
                    self.tool = tool;
                    self.clearFields();
                    c.changed = true;
                }
            }
        }
        const keil = self.tool == .keil;
        if (keil and !self.keil_enabled) return;
        const executable = buffer(c, &self.executable);
        const project = buffer(c, &self.project);
        const target = buffer(c, &self.target);
        const tool_hint = if (keil) "UV4.exe" else tr(l, "Leave blank to find PlatformIO on PATH", "留空则从 PATH 查找 PlatformIO");
        const project_label = if (keil) tr(l, "Keil project file", "Keil 工程文件") else tr(l, "PlatformIO project file", "PlatformIO 项目文件");
        const project_hint = if (keil) ".uvprojx / .uvproj" else tr(l, "Leave blank to use the project's platformio.ini", "留空则使用项目根目录下的 platformio.ini");
        if (pathField(c, l, "executable", tr(l, "Build tool executable", "构建工具可执行文件"), tool_hint, tr(l, "Browse for executable", "浏览可执行文件"), executable, !self.allowed)) self.request = .pick_tool;
        if (pathField(c, l, "project", project_label, project_hint, tr(l, "Browse for project file", "浏览项目文件"), project, !self.allowed)) self.request = .pick_project;
        const label = if (keil) tr(l, "Build target (optional)", "构建目标（可选）") else tr(l, "Environment name (optional)", "环境名称（可选）");
        if (keil) note(c, tr(l, "Flash requires an explicit target name.", "烧录必须填写目标名称。"));
        ui.text(c, label, .{});
        _ = ui.textField(c, label, target, .{
            .key = "target",
            .placeholder = if (keil) tr(l, "Use the current µVision target", "使用当前 µVision 目标") else tr(l, "Use the project's default environments", "使用项目的默认环境"),
        });
        note(c, tr(l, "Builds use files on disk, not unsaved editor drafts. Save all workspace edits before reviewing a build.", "构建读取磁盘上的文件，不使用编辑器中未保存的草稿。审核构建前，请先保存工作区中的所有修改。"));
    }

    fn drawLog(self: *State, c: *ui.Context, l: Locale, output: []const u8, flashing: bool) void {
        {
            const header = ui.div(c).row().wFull().itemsCenter().gap(c.theme.controls.gap);
            defer header.end();
            ui.text(c, if (flashing) tr(l, "Flash log", "烧录日志") else tr(l, "Build log", "构建日志"), .{ .weight = .semibold });
            const clipboard = c.clipboard;
            if (ui.button(c, tr(l, "Copy Log", "复制日志"), .{ .key = "copy-log", .disabled = clipboard == null }).clicked)
                self.copy_failed = !clipboard.?.write(output);
        }
        if (self.copy_failed) note(c, tr(l, "Could not copy the build log.", "无法复制构建日志。"));
        // Unlike textField's read-only mode, this needs no second copy of the host's log.
        ui.text(c, output, .{ .mono = true, .wrap = true });
    }
};

fn buffer(c: *ui.Context, slot: *?ui.EditBuffer) *ui.EditBuffer {
    if (slot.* == null) {
        slot.* = ui.EditBuffer.init(c.gpa);
        slot.*.?.max_bytes = std.Io.Dir.max_path_bytes;
        slot.*.?.reject_nul = true;
    }
    return &slot.*.?;
}

fn filled(slot: *const ?ui.EditBuffer) bool {
    return if (slot.*) |*value| std.mem.trim(u8, value.text(), " \t").len != 0 else false;
}

fn pathField(c: *ui.Context, l: Locale, key: []const u8, label: []const u8, hint: []const u8, browse: []const u8, value: *ui.EditBuffer, disabled: bool) bool {
    ui.text(c, label, .{});
    c.key(key);
    const row = ui.div(c).row().wFull().itemsCenter().gap(c.theme.controls.gap);
    defer row.end();
    {
        const field = ui.div(c).w(0).grow(1);
        defer field.end();
        _ = ui.textField(c, label, value, .{ .key = "value", .placeholder = hint });
    }
    return ui.button(c, tr(l, "Browse…", "浏览…"), .{ .key = "browse", .accessible_name = browse, .disabled = disabled }).clicked;
}

fn phaseLabel(l: Locale, phase: Phase, flashing: bool) []const u8 {
    if (flashing) return switch (phase) {
        .checking => tr(l, "Preparing flash…", "正在准备烧录…"),
        .approval => tr(l, "Flash awaiting confirmation", "烧录等待确认"),
        .running => tr(l, "Flashing…", "正在烧录…"),
        .succeeded => tr(l, "Flash succeeded", "烧录成功"),
        .warnings, .failed => tr(l, "Flash failed; check the log", "烧录失败，请查看日志"),
        .canceled => tr(l, "Flash canceled", "烧录已取消"),
    };
    return switch (phase) {
        .checking => tr(l, "Preparing build review…", "正在准备构建审核…"),
        .approval => tr(l, "Build awaiting approval", "构建等待批准"),
        .running => tr(l, "Building…", "正在构建…"),
        .succeeded => tr(l, "Build succeeded", "构建成功"),
        .warnings => tr(l, "Build completed with warnings", "构建完成，有警告"),
        .failed => tr(l, "Build failed", "构建失败"),
        .canceled => tr(l, "Task canceled", "任务已取消"),
    };
}

fn note(c: *ui.Context, message: []const u8) void {
    ui.text(c, message, .{ .wrap = true, .color = c.theme.muted });
}

fn tr(l: Locale, en: []const u8, zh: []const u8) []const u8 {
    return if (l == .zh_cn) zh else en;
}

test "embedded review is explicit and closing preserves a running task and its form" {
    const Harness = struct {
        state: State = .{ .open = true, .allowed = true },

        fn draw(self: *@This(), c: *ui.Context) void {
            self.state.draw(c, .en);
        }
    };
    var harness: Harness = .{};
    defer harness.state.deinit();
    const state = &harness.state;
    var tester = try ui.Tester.init(std.testing.allocator, .{ .size = .{ .w = 720, .h = 700 } });
    defer tester.deinit();
    const view = ui.View.init(&harness, Harness.draw);
    tester.frame(view);
    tester.clickAt(.{ .x = 4, .y = 4 });
    try std.testing.expect(state.open);
    try tester.click("Browse for project file");
    try std.testing.expectEqual(Request.pick_project, state.request.?);
    state.request = null;
    try tester.click("PlatformIO project file");
    tester.typeText("board/platformio.ini");
    try tester.click("Review Build");
    try std.testing.expectEqual(Request.review, state.request.?);
    try std.testing.expect(!tester.has("Approve and Build"));

    state.request = null;
    state.snapshot = .{ .phase = .approval, .details = "pio run --project-conf board/platformio.ini" };
    tester.frame(view);
    try tester.expectText(state.snapshot.?.details);
    try std.testing.expect(state.request == null);
    try tester.click("Approve and Build");
    try std.testing.expectEqual(Request.approve, state.request.?);

    state.request = null;
    state.snapshot = .{ .phase = .running, .output = "Compiling\n" };
    tester.frame(view);
    try tester.click("Copy Log");
    try std.testing.expectEqualStrings("Compiling\n", tester.ctx.clipboard.?.read(tester.ctx.alloc()).?);
    tester.key(.escape, .{});
    try std.testing.expect(!state.open and state.request == null);
    state.open = true;
    state.allowed = false;
    tester.frame(view);
    try tester.click("Cancel Task");
    try std.testing.expectEqual(Request.cancel, state.request.?);

    state.request = null;
    state.snapshot = .{ .phase = .canceled, .exit_code = 1 };
    tester.frame(view);
    try tester.expectText("Exit code: 1");
    try std.testing.expectEqualStrings("board/platformio.ini", state.project.?.text());
    state.allowed = true;
    tester.frame(view);
    try tester.click("Keil µVision");
    try std.testing.expect((try tester.node("Review Build")).semantic.button.disabled);
    try tester.click("PlatformIO");
    try std.testing.expectEqualStrings("", state.project.?.text());
}

test "embedded review requires an explicit Keil target and a separate flash confirmation" {
    const t = std.testing;
    const Harness = struct {
        state: State = .{ .open = true, .allowed = true, .keil_enabled = true, .tool = .keil },
        fn draw(self: *@This(), c: *ui.Context) void {
            self.state.draw(c, .en);
        }
    };
    var harness: Harness = .{};
    defer harness.state.deinit();
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 720, .h = 700 } });
    defer tester.deinit();
    const view = ui.View.init(&harness, Harness.draw);
    const state = &harness.state;
    tester.frame(view);
    try state.executable.?.setText("C:\\Keil\\UV4.exe");
    try state.project.?.setText("demo.uvprojx");
    tester.frame(view);
    try t.expect((try tester.node("Review Flash")).semantic.button.disabled);
    try state.target.?.setText("Board A");
    tester.frame(view);
    try tester.click("Review Flash");
    try t.expectEqual(Request.flash, state.request.?);
    state.request = null;
    state.snapshot = .{ .operation = .flash, .phase = .approval, .details = "demo.uvprojx / Board A" };
    tester.frame(view);
    try t.expect(!tester.has("Approve and Build") and state.request == null);
    try tester.click("Confirm Flash");
    try t.expectEqual(Request.approve, state.request.?);
}
