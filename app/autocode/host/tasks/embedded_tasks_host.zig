//! Dispatches explicit embedded build requests; no project opens or package installs execute tools.
const std = @import("std");
const Workbench = @import("../../workbench.zig").Workbench;
const View = @import("autocode_shell").EmbeddedTasks;
const trust = @import("../workspace/workspace_trust.zig");
const privatePath = @import("../workspace/workspace_private.zig").private;
const files = @import("autocode_project").editor_file;
const Build = @import("../../platform/windows/build/embedded.zig").Run;
const tr = @import("autocode_i18n").Locale;
pub const Host = struct {
    run: ?*Build = null,
    frame: ?std.heap.ArenaAllocator = null,
    was_open: bool = false,
    approved: bool = false,

    pub fn beforeFrame(self: *Host, app: *Workbench) void {
        const view = &app.shell.embedded_tasks;
        view.allowed = trust.executionRoot(app) != null and app.language.runtime != null;
        view.keil_enabled = app.config.keil_tasks;
        view.snapshot = null;
        self.was_open = view.open;
        if (!view.open) return;
        const run = self.run orelse return;
        if (self.frame == null) self.frame = .init(app.allocator);
        _ = self.frame.?.reset(.retain_capacity);
        view.snapshot = run.snapshot(self.frame.?.allocator()) catch {
            view.notice = message(app.shell.locale, "Could not display build output.", "无法显示构建输出。");
            return;
        };
    }

    pub fn afterFrame(self: *Host, app: *Workbench) void {
        const view = &app.shell.embedded_tasks;
        const request = view.request;
        view.request = null;
        if (!view.open) {
            if (!self.approved) if (self.run) |run| run.cancel();
            return;
        }
        if (!self.was_open and self.run != null) app.window.waker().wake();
        const action = request orelse return;
        defer app.window.waker().wake();
        view.notice = null;
        self.handle(app, action) catch |err| {
            const l = app.shell.locale;
            view.notice = switch (err) {
                error.RestrictedWorkspace => message(l, "Open and trust a local project first.", "请先打开并信任本地项目。"),
                error.KeilDisabled => message(l, "Install and enable Keil Task for Autocode first.", "请先安装并启用 Keil Task for Autocode。"),
                error.InvalidProject => message(l, "Choose a supported project file inside this workspace.", "请选择当前工作区内受支持的工程文件。"),
                error.FlashTargetRequired => message(l, "Enter a Keil target name before flashing.", "请先填写 Keil 烧录目标名称。"),
                error.UnsavedDrafts => message(l, "Save your workspace edits before building.", "请先保存工作区中的修改，再执行构建。"),
                error.DialogFailed => message(l, "Could not open the file picker. You can enter the path instead.", "无法打开文件选择器，请手动输入路径。"),
                else => @errorName(err),
            };
        };
    }

    fn handle(self: *Host, app: *Workbench, action: View.Request) !void {
        if (action == .cancel) {
            if (self.run) |run| run.cancel();
            return;
        }
        if (!trust.validateExecutionRoot(app)) return error.RestrictedWorkspace;
        const root = trust.executionRoot(app) orelse return error.RestrictedWorkspace;
        const runtime = app.language.runtime orelse return error.RestrictedWorkspace;
        const view = &app.shell.embedded_tasks;
        const executable = if (view.executable) |*buffer| buffer else return;
        const project = if (view.project) |*buffer| buffer else return;
        const target = if (view.target) |*buffer| buffer else return;
        if (view.tool == .keil and !app.config.keil_tasks) return error.KeilDisabled;
        if (action == .pick_tool or action == .pick_project) {
            const title = if (action == .pick_tool) message(app.shell.locale, "Select Build Tool", "选择构建工具") else message(app.shell.locale, "Select Project File", "选择工程文件");
            const picked = try app.window.pickPath(app.allocator, title, .file) orelse return;
            defer app.allocator.free(picked);
            if (!view.open or app.window.closed) return;
            if (action == .pick_tool) {
                if (view.executable) |*buffer| try buffer.setText(picked);
            } else if (view.project) |*buffer| try buffer.setText(picked);
            return;
        }
        for (app.editor.buffers.items) |*buffer| if (buffer.dirty) return error.UnsavedDrafts;
        var scratch: std.heap.ArenaAllocator = .init(app.allocator);
        defer scratch.deinit();
        const path = try relativeProject(scratch.allocator(), root, trimmed(project), view.tool);
        for (path, 0..) |ch, at| {
            if (ch == '/' and privatePath(app.config.general, path[0..at])) return error.InvalidProject;
        }
        if (privatePath(app.config.general, path)) return error.InvalidProject;
        if (action == .approve) {
            if (self.run) |run| if (view.snapshot != null and view.snapshot.?.phase == .approval) {
                run.approve();
                self.approved = true;
            };
            return;
        }
        if (self.run) |old| {
            if (!old.isDone()) return;
            old.deinit();
            self.run = null;
            view.snapshot = null;
        }
        self.approved = false;
        self.run = try Build.start(.{
            .gpa = app.allocator,
            .io = app.io,
            .env = runtime.env,
            .config = runtime.config,
            .exe = runtime.exe,
            .root = root,
            .root_inode = app.workspace_trust.inode,
            .tool = view.tool,
            .executable = trimmed(executable),
            .project = path,
            .target = trimmed(target),
            .operation = switch (action) {
                .rebuild => .rebuild,
                .flash => .flash,
                else => .build,
            },
            .waker = app.window.waker(),
        });
    }

    pub fn stop(self: *Host, app: *Workbench) void {
        if (self.run) |run| run.deinit();
        self.run = null;
        self.was_open = false;
        const view = &app.shell.embedded_tasks;
        view.deinit();
        self.approved = false;
    }

    pub fn deinit(self: *Host, app: *Workbench) void {
        self.stop(app);
        if (self.frame) |*arena| arena.deinit();
        self.frame = null;
    }
};

fn trimmed(buffer: *const @import("zigui_ui").EditBuffer) []const u8 {
    return std.mem.trim(u8, buffer.text(), " \t");
}

fn message(locale: tr, en: []const u8, zh: []const u8) []const u8 {
    return if (locale == .zh_cn) zh else en;
}

fn relativeProject(a: std.mem.Allocator, root: []const u8, value: []const u8, tool: View.Tool) ![]const u8 {
    const root_path = std.mem.trimEnd(u8, root, "/\\");
    const input = if (value.len == 0 and tool == .platformio) "platformio.ini" else value;
    const path = try a.dupe(u8, input);
    const base = try a.dupe(u8, root_path);
    for (path) |*ch| if (ch.* == '\\') {
        ch.* = '/';
    };
    for (base) |*ch| if (ch.* == '\\') {
        ch.* = '/';
    };
    const rel = if (path.len > base.len and path[base.len] == '/' and std.os.windows.eqlIgnoreCaseWtf8(path[0..base.len], base)) path[base.len + 1 ..] else path;
    if (!files.validRelative(rel)) return error.InvalidProject;
    const valid = switch (tool) {
        .platformio => std.ascii.eqlIgnoreCase(std.Io.Dir.path.basename(rel), "platformio.ini"),
        .keil => std.ascii.endsWithIgnoreCase(rel, ".uvprojx") or std.ascii.endsWithIgnoreCase(rel, ".uvproj"),
    };
    return if (valid) rel else error.InvalidProject;
}

test "embedded tasks admit only supported workspace project files" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = "C:\\Work\\Board";
    try t.expectEqualStrings("platformio.ini", try relativeProject(a, root, "", .platformio));
    try t.expectEqualStrings("demo/a.uvprojx", try relativeProject(a, root, "c:/work/board/demo/a.uvprojx", .keil));
    try t.expectError(error.InvalidProject, relativeProject(a, root, "C:\\Work\\BoardOther\\a.uvprojx", .keil));
    try t.expectError(error.InvalidProject, relativeProject(a, root, "C:\\Work\\Board\\..\\a.uvproj", .keil));
    try t.expectError(error.InvalidProject, relativeProject(a, root, "platformio.ini", .keil));
}
