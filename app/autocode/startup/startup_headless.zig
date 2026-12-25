//! Dispatches hidden startup scenarios and writes their rendered PNGs.
const base = @import("zigui_base");
const std = @import("std");
const ui = @import("zigui_ui");
const project = @import("autocode_project");
const cli = @import("startup_cli.zig");
const Workbench = @import("../workbench.zig").Workbench;
const settings_window = @import("../host/settings/settings_window.zig");
const settings_log_viewer = @import("../host/settings/settings_log_viewer.zig");
const theme_pack = @import("startup_theme_pack.zig");
const smoke = @import("startup_smoke.zig");
const clickWindow = smoke.clickWindow;

/// The caller keeps the capture snapshot alive through workbench and window teardown.
pub fn run(
    app: *Workbench,
    options: cli.Options,
    original_theme: ui.Theme,
    arena: std.mem.Allocator,
    capture_tree: *?project.Snapshot,
) !void {
    const window = app.window;
    if (options.smoke_theme) |action| return theme_pack.checkExtension(app, action, arena);
    if (options.theme_pack) |id| {
        try theme_pack.openPackPicker(app, id);
        if (options.smoke) return theme_pack.smokePack(app, id);
        if (options.capture_view == .theme and options.capture != null) {
            return captureFrame(app, window, options.capture.?);
        }
    }
    // A capture shows the real tree without starting the watcher thread.
    if (options.capture != null) if (options.workspace) |path| {
        app.shell.project_name = std.Io.Dir.path.basename(path);
        app.shell.workspace.tree_root_name = app.shell.project_name;
        var model = try project.Model.init(app.allocator, app.io, path, .{});
        defer model.deinit();
        capture_tree.* = try model.scan(.{});
        app.shell.workspace.status = .ready;
        app.shell.workspace.setEntries(capture_tree.*.?.items());
        app.shell.showProjectSidebar();
    };
    window.frame();
    switch (options.capture_view) {
        .model_services, .model_picker, .model_settings, .route_settings, .coding_partners => return captureSettings(app, options.capture_view, options.capture.?),
        .chat_model_picker => return captureChatPicker(app, options.capture.?),
        .terminal => {
            try smoke.checkTerminal(app);
            try clickWindow(window, app.shell.locale.text(.terminal));
            return captureFrame(app, window, options.capture.?);
        },
        .keymap_settings => {
            app.shell.preferences.show(.keymap);
            try settings_window.open(app, false, .{ .w = 897, .h = 712 });
            const child = app.settings_window.?;
            try captureFrame(app, child, options.capture.?);
            const zh = app.shell.locale == .zh_cn;
            try clickWindow(child, if (zh) "打开键位映射" else "Open Keymap");
            window.frame();
            if (app.settings_window != null or app.shell.active_tab != .keymap) return error.KeymapEditorMissing;
            return;
        },
        .logs_settings => return captureLogs(app, options.capture.?),
        .terminal_settings, .general_settings, .appearance_settings, .editor_settings, .languages_tools_settings, .search_files_settings, .window_layout_settings, .panels_settings, .debugger_settings, .version_control_settings, .agent_chat_settings => |page| {
            const terminal = page == .terminal_settings;
            const appearance = page == .appearance_settings;
            const editor = page == .editor_settings;
            const languages = page == .languages_tools_settings;
            const search_files = page == .search_files_settings;
            const window_layout = page == .window_layout_settings;
            const panels = page == .panels_settings;
            const debugger = page == .debugger_settings;
            const version_control = page == .version_control_settings;
            const agent_chat = page == .agent_chat_settings;
            app.shell.preferences.show(if (terminal) .terminal else if (appearance) .appearance else if (editor) .editor else if (languages) .languages_tools else if (search_files) .search_files else if (window_layout) .window_layout else if (panels) .panels else if (debugger) .debugger else if (version_control) .version_control else if (agent_chat) .agent_chat else .general);
            try settings_window.open(app, false, .{ .w = 900, .h = 743 });
            if ((terminal or appearance) and app.shell.preferences.terminal_families.len == 0)
                return error.TerminalFontCatalogMissing;
            const settings = app.settings_window.?;
            // Windows can limit HWND height to the monitor; use the same native text
            // system and view in an offscreen viewport for the full scrolling page.
            var capture = try ui.Tester.initWith(app.allocator, settings.ctx.text, .{
                .size = .{ .w = 900, .h = if (editor) 16000 else if (languages) 3950 else if (appearance) 3700 else if (terminal) 2580 else if (search_files) 1720 else if (window_layout) 4900 else if (panels) 7700 else if (debugger) 743 else if (version_control) 2700 else if (agent_chat) 3650 else 1620 },
                .theme = settings.ctx.theme,
            });
            defer capture.deinit();
            capture.frame(settings.view);
            const zh = app.shell.locale == .zh_cn;
            const last = if (editor)
                (if (zh) "LSP 文档颜色" else "LSP Document Colors")
            else if (languages and app.shell.preferences.editor_languages.len != 0)
                try std.fmt.allocPrint(arena, "{s}: {s}", .{ if (zh) "配置" else "Configure", app.shell.preferences.editor_languages[app.shell.preferences.editor_languages.len - 1] })
            else if (languages)
                if (zh) "编辑防抖（毫秒）" else "Edit Debounce (milliseconds)"
            else if (appearance)
                (if (zh) "在 settings.json 中编辑：换行参考线" else "Edit in settings.json: Wrap Guides")
            else if (terminal)
                (if (zh) "显示滚动条" else "Show Scrollbar")
            else if (search_files)
                (if (zh) "删除时关闭文件" else "Close on File Delete")
            else if (window_layout)
                (if (zh) "水平拆分方向" else "Horizontal Split Direction")
            else if (panels) blk: {
                const title = @import("autocode_settings_contract").editor.field(.debugger_dock).title;
                break :blk if (zh) title.zh else title.en;
            } else if (debugger) blk: {
                const title = @import("autocode_settings_contract").editor.field(.debugger_format_dap_log_messages).title;
                break :blk if (zh) title.zh else title.en;
            } else if (version_control) blk: {
                const title = @import("autocode_settings_contract").editor.field(.git_show_stage_restore_buttons).title;
                break :blk if (zh) title.zh else title.en;
            } else if (agent_chat) blk: {
                const title = @import("autocode_settings_contract").editor.field(.agent_chat_notify_only_in_background).title;
                break :blk if (zh) title.zh else title.en;
            } else (if (zh) "自动更新" else "Auto Update");
            const control = try capture.find(last);
            if (control.y + control.h > capture.ctx.size.h) return error.SettingsCaptureClipped;
            var pixmap = try capture.render(settings.ctx.theme.background);
            defer pixmap.deinit(app.allocator);
            return writeCapture(app, pixmap, options.capture.?);
        },
        else => {},
    }
    try smoke.exerciseWorkbench(app, options, original_theme);
    if (options.capture) |path| try captureFrame(app, window, path);
}

fn captureLogs(app: *Workbench, path: []const u8) !void {
    var memory = settings_log_viewer.LogMemorySink.init(app.allocator, app.io);
    defer memory.deinit();
    const fixture = base.Logger.init(memory.sink(null), base.log.ioClock(&app.io), .debug);
    fixture.info("app.workbench.started", .{});
    fixture.debug("app.logging.debug_enabled", .{});
    fixture.warn("app.projects.recent_load_failed", .{ .code = base.Code.storage });
    var scan = base.log.Span.start(fixture, base.log.ioMonotonicClock(&app.io), @fromBackingInt(@intCast(0x3fafe34f12345678)));
    scan.event(.info, "app.workspace.scan_started", .{});
    scan.finish("app.workspace.scan_finished", .success, .{});
    var lsp = base.log.Span.start(fixture, base.log.ioMonotonicClock(&app.io), @fromBackingInt(@intCast(0x1816536312345678)));
    lsp.event(.info, "app.lsp.startup.started", .{});
    lsp.finish("app.lsp.startup.finished", .{ .failure = .timeout }, .{});
    const page = &app.shell.preferences;
    const source = page.logs.source;
    defer page.logs.source = source;
    settings_log_viewer.installLogViewer(app, null, &memory);
    page.showLogs();
    page.logs.visible = true;
    try settings_window.open(app, false, .{ .w = 900, .h = 743 });
    const window = app.settings_window.?;
    window.frame();
    return captureFrame(app, window, path);
}

fn captureChatPicker(app: *Workbench, path: []const u8) !void {
    const window = app.window;
    const chat = app.shell.conversation.?;
    // Isolated visual fixture: no CLI, model request, or credentials.
    chat.native_models = .{ .ready = &.{
        .{ .id = "fixture-chat", .provider = "example", .label = "Example Chat" },
        .{
            .id = "fixture-reasoning",
            .provider = "example",
            .label = "Example Reasoning",
            .efforts = 0b0011100,
        },
    } };
    const index = try chat.newSession(.omp);
    chat.sessionAtMut(index).source = null;
    app.shell.revealConversation(&window.ctx);
    window.frame();
    const zh = app.shell.locale == .zh_cn;
    try clickWindow(window, if (zh) "OMP · 引擎默认" else "OMP · Engine default");
    try clickWindow(window, "Example Reasoning (example/fixture-reasoning)");
    const rail_label = if (zh) "推理强度: 默认" else "Reasoning: Default";
    const before = try pickerRailRect(window, rail_label);
    try clickWindow(window, rail_label);
    window.ctx.input.pushKey(.{ .key = .end });
    window.frame();
    if (!chat.model_popup.open or chat.sessionAt(index).effort != .high) return error.ChatPickerMissing;
    if (!std.meta.eql(before, try pickerRailRect(window, if (zh) "推理强度: 高" else "Reasoning: High")))
        return error.ChatPickerMoved;
    try clickWindow(window, if (zh) "中" else "Medium");
    if (!chat.model_popup.open or chat.sessionAt(index).effort != .medium) return error.ChatPickerMissing;
    if (!std.meta.eql(before, try pickerRailRect(window, if (zh) "推理强度: 中" else "Reasoning: Medium")))
        return error.ChatPickerMoved;
    const label = if (zh) "权限" else "Permissions";
    try clickWindow(window, label);
    try clickWindow(window, if (zh) "接受编辑" else "Accept edits");
    if (!chat.model_popup.open or chat.sessionAt(index).omp_permission != .accept_edits) return error.ChatPickerMissing;
    try captureFrame(app, window, path);
    try clickWindow(window, label);
    const permission_path = try std.fmt.allocPrint(app.allocator, "{s}.permissions.png", .{path});
    defer app.allocator.free(permission_path);
    try captureFrame(app, window, permission_path);
    window.ctx.input.pushKey(.{ .key = .escape });
    window.frame();
    window.ctx.input.pushKey(.{ .key = .escape });
    window.frame();
    const turn = try chat.begin(index, if (zh) "检查项目文件" else "Inspect project files", false);
    chat.running.?.started_ms = window.ctx.time_ms -| 89_000;
    try chat.apply(turn, .{ .progress = .awaiting_reply });
    try chat.apply(turn, .{ .thought_delta = "**Plan**\n\n1. Read the manifest.\n2. Check the build target." });
    try chat.apply(turn, .{ .tool_started = .{ .id = 1, .label = "read", .input = "{\"path\":\"build.zig\"}" } });
    try chat.apply(turn, .{ .tool_finished = .{ .id = 1, .failed = true, .output = "Fixture file is missing." } });
    try chat.apply(turn, .{ .thought_delta = "Check the working directory before retrying." });
    window.frame();
    try clickWindow(window, if (zh) "思考过程 1" else "Thought process 1");
    try clickWindow(window, if (zh) "工具 read" else "Tool read");
    for ([_][]const u8{ if (zh) "思考了 2 次 · 调用了 1 个工具 · 1 个失败" else "Thought 2 times · Called 1 tool · 1 failed", "Fixture file is missing." }) |name| {
        for (window.ctx.nodes.items) |node| {
            if (std.mem.eql(u8, node.name orelse continue, name) and node.rect.y > 0 and node.rect.y + node.rect.h < window.ctx.size.h and node.rect.w > 0) break;
        } else return error.ChatActivityClipped;
    }
    const activity_path = try std.fmt.allocPrint(app.allocator, "{s}.activity.png", .{path});
    defer app.allocator.free(activity_path);
    return captureFrame(app, window, activity_path);
}

fn pickerRailRect(window: *ui.platform.Window, label: []const u8) !ui.Rect {
    for (window.ctx.nodes.items) |node| {
        if (node.semantic == .slider and std.mem.eql(u8, node.name orelse continue, label)) return node.rect;
    }
    return error.ChatPickerMissing;
}

fn captureSettings(app: *Workbench, view: cli.CaptureView, path: []const u8) !void {
    const window = app.window;
    app.shell.dispatchCommand(&window.ctx, if (view == .coding_partners) .open_coding_partners else .open_model_services);
    try settings_window.open(app, false, .{ .w = 900, .h = 743 });
    if (view == .coding_partners) try clickWindow(app.settings_window.?, "DeepSeek Harness");
    if (view != .coding_partners) {
        const window_settings = app.settings_window.?;
        try clickWindow(window_settings, "Fenno");
        // Visual fixtures use public-shaped IDs, never credentials or network requests.
        if (view == .model_picker) app.shell.preferences.services.?.showDiscovery(&.{
            "codex-auto-review",
            "gpt-5.6-luna",
            "gpt-5.6-sol",
            "gpt-6-luna",
            "gpt-6.2-astra",
            "gpt-image-2",
            "gpt-image-2.5-flare",
            "grok-imagine-image",
            "grok-2-image",
            "qwen-chat",
        });
        if (view == .model_settings) {
            const label = if (app.shell.locale == .zh_cn) "模型设置: gpt-6.2-astra" else "Model settings: gpt-6.2-astra";
            try clickWindow(window_settings, label);
            const dialog = &app.shell.preferences.services.?.model_settings;
            if (!dialog.is_open) return error.ModelSettingsMissing;
            dialog.more = true;
        }
        if (view == .route_settings) {
            try clickWindow(window_settings, if (app.shell.locale == .zh_cn) "线路设置" else "Endpoint settings");
            if (!app.shell.preferences.services.?.route_settings.is_open) return error.RouteSettingsMissing;
        }
        // Match the reference's resting selection rather than a focused row.
        window_settings.ctx.setFocus(0);
        window_settings.frame();
        if (view == .route_settings) {
            try clickWindow(window_settings, if (app.shell.locale == .zh_cn) "协议" else "Protocol");
            for ([_][]const u8{ "OpenAI Chat", "OpenAI Responses", "Anthropic Messages" }) |label| {
                for (window_settings.ctx.nodes.items) |node| {
                    if (node.interactive and std.mem.eql(u8, node.name orelse continue, label)) break;
                } else return error.RouteProtocolOptionMissing;
            }
        }
        if (view == .model_services) {
            // A saved key stays masked; show its hover controls in this capture.
            const label = if (app.shell.locale == .zh_cn) "打开 API 密钥管理" else "Open API key management";
            for (window_settings.ctx.nodes.items) |node| {
                if (!node.interactive or !std.mem.eql(u8, node.name orelse continue, label)) continue;
                window_settings.ctx.input.pointer = node.rect.center();
                window_settings.frame();
                break;
            }
        }
    }
    return captureFrame(app, app.settings_window.?, path);
}

fn captureFrame(app: *const Workbench, window: *ui.platform.Window, path: []const u8) !void {
    const pixmap = window.pixmap orelse return error.WorkbenchFrameMissing;
    return writeCapture(app, pixmap, path);
}

fn writeCapture(app: *const Workbench, pixmap: ui.png.Pixmap, path: []const u8) !void {
    const bytes = try ui.png.encode(app.allocator, pixmap);
    defer app.allocator.free(bytes);
    try std.Io.Dir.cwd().writeFile(app.io, .{ .sub_path = path, .data = bytes });
}
