//! Native Windows entry for the Autocode workspace.
const git_askpass = @import("platform/windows/git/askpass.zig");
const std = @import("std");
const ui = @import("zigui_ui");
const base = @import("zigui_base");
const shell = @import("autocode_shell");
const settings = @import("autocode_settings");
const Workbench = @import("workbench.zig").Workbench;
const settings_log_viewer = @import("host/settings/settings_log_viewer.zig");
const settings_projection = @import("host/settings/settings_projection.zig");
const project = @import("autocode_project");
const ExtensionHost = @import("host/extensions/extension_host.zig").Host;
const file_icons = @import("host/extensions/icon_provider.zig");
const Options = @import("startup/startup_cli.zig").Options;
const startup_headless = @import("startup/startup_headless.zig");
const theme_pack = @import("startup/startup_theme_pack.zig");
const runtime_dirs = @import("startup/runtime_dirs.zig");
const locations = @import("host/workspace/workspace_locations.zig");
const location_paths = @import("host/workspace/workspace_location_paths.zig");
const routing = @import("platform/windows/window/routing.zig");
const editor_session = @import("host/editor/workspace_editor_session.zig");
const conversation_history = @import("host/agents/conversation_history.zig");
const panic_log = @import("platform/windows/logging/panic_log.zig");
const trace_console = @import("platform/windows/logging/trace_console.zig");
const StartupTiming = @import("startup/startup_timing.zig").Timing;

pub const panic = panic_log.Panic;

const ProviderHost = @import("host/model_services/model_services_adapter.zig").Host;
const ModelServices = @import("autocode_model_services").Service;
const partner_settings = @import("agents/engines/partner_settings.zig");
const EngineManager = @import("agents/engines/manager.zig").Manager;
test {
    _ = @import("startup/startup_cli.zig");
    _ = @import("host/agents/plan_host.zig");
    _ = @import("host/workspace/workspace_locations.zig");
    _ = @import("host/workspace/workspace_locations_test.zig");
    _ = @import("host/workspace/recent_projects.zig");
    _ = @import("host/model_services/model_services_adapter_test.zig");
    _ = @import("platform/windows/images/provider_import.zig");
    _ = @import("host/workspace/workspace_view_test.zig");
    _ = @import("host/terminal/terminal_host.zig");
    _ = @import("host/editor/workspace_editor.zig");
    _ = @import("host/editor/workspace_definition.zig");
    _ = @import("host/editor/definition_position.zig");
    _ = @import("host/workspace/workspace_trust.zig");
    _ = @import("host/workspace/workspace_trust_test.zig");
    _ = @import("host/settings/keymap_host_test.zig");
    _ = @import("host/git/git_avatar_host.zig");
    _ = conversation_history;
    _ = @import("host/logging/log_viewer_memory.zig");
    _ = trace_console;
    _ = StartupTiming;
    _ = file_icons;
    _ = @import("workbench.zig");
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var timing = StartupTiming.start(io, init.environ_map.get("AUTOCODE_STARTUP_TIMING"));
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    // git runs this executable as GIT_ASKPASS / SSH_ASKPASS; answer and exit before any startup work.
    if (init.environ_map.get(git_askpass.env_name)) |pipe| {
        if (args.len >= 2) std.process.exit(git_askpass.helper(pipe, args[1..]));
    }
    const options = try Options.parse(args);
    const smoke = options.smoke or options.capture != null;
    if (smoke) timing = null;
    StartupTiming.mark(&timing, .args);
    const exe_dir = try runtime_dirs.openExeDir(io);
    defer exe_dir.close(io);
    const logs = runtime_dirs.openChild(io, exe_dir, "logs") catch null;
    defer if (logs) |dir| dir.close(io);
    if (logs) |dir| panic_log.install(io, dir, init.gpa);
    const config_dir = try runtime_dirs.openConfig(io, exe_dir, options.config_dir);
    defer config_dir.close(io);
    StartupTiming.mark(&timing, .runtime_dirs);
    var config = try settings.Config.load(init.gpa, io, config_dir);
    defer config.deinit();
    if (options.agent_plan) |path| {
        return @import("host/agents/plan_host.zig").run(init.gpa, io, init.environ_map, config_dir, &config.editor, options.workspace.?, path, options.agent_result.?);
    }
    StartupTiming.mark(&timing, .config);
    var log_memory = settings_log_viewer.LogMemorySink.init(init.gpa, io);
    defer log_memory.deinit();
    var sink: base.DatedFileSink = undefined;
    const level_choice = logLevel(init.environ_map.get("AUTOCODE_LOG"), config.general.log_level);
    var live_level: std.atomic.Value(u8) = .init(@backingInt(level_choice.level orelse .info));
    var console: ?trace_console.Sink = null;
    const log: base.Logger = if (level_choice.level != null) blk: {
        if (logs) |dir| sink = .open(io, dir, "autocode", base.DatedFileSink.default_keep, base.FileSink.default_max_bytes);
        const primary = log_memory.sink(if (logs != null) &sink else null);
        console = trace_console.Sink.open(io, init.environ_map.get("AUTOCODE_LOG_CONSOLE"), init.environ_map.get("NO_COLOR"), primary);
        var logger: base.Logger = .init(if (console) |*out| out.sink() else primary, base.log.ioClock(&io), .debug);
        logger.shared_min_level = &live_level;
        break :blk logger;
    } else .disabled;
    if (level_choice.invalid) log.warn("app.logging.invalid_level", .{ .code = base.Code.invalid_input });
    log.debug("app.logging.debug_enabled", .{});
    const target = if (smoke) null else location_paths.startupTarget(init.gpa, io, options) catch null;
    defer if (target) |value| value.deinit(init.gpa);
    if (target) |value| {
        const behavior = options.open_behavior orelse config.general.cli_default_open_behavior;
        if (options.canRoute() and behavior == .existing_window and routing.forward(init.gpa, io, config_dir, value.path)) return;
    }
    StartupTiming.mark(&timing, .logging);
    const History = @import("host/workspace/recent_projects.zig").History;
    var recent: ?History = if (smoke) null else History.load(init.gpa, io, config_dir) catch blk: {
        log.warn("app.projects.recent_load_failed", .{ .code = base.Code.storage });
        break :blk null;
    };
    defer if (recent) |*history| history.deinit(init.gpa);
    StartupTiming.mark(&timing, .recent_projects);
    const system = settings_projection.systemAppearance();
    const prefs = config.projectUi(system);
    var text = try ui.platform.DirectWriteText.init(init.gpa, .{ .log = log });
    defer text.deinit();
    StartupTiming.mark(&timing, .directwrite);
    var history = conversation_history.History.init(init.gpa, io, config_dir);
    defer history.deinit();
    var chat = shell.Conversation.init(init.gpa);
    defer chat.deinit();
    if (!smoke) history.load(&chat) catch {
        chat.history_unavailable = true;
        log.warn("app.chat.history_load_failed", .{ .code = base.Code.storage });
    };
    if (options.replay) |path| loadReplay(&chat, init.gpa, io, path) catch |err| {
        if (smoke) return err;
        chat.showReplayFailure();
        log.warn("app.replay.import_failed", .{});
    };
    chat.hideEmptyInitialTab();
    StartupTiming.mark(&timing, .chat_history);
    var terminal: shell.TerminalPane = .{};
    var window: ui.platform.Window = undefined;
    var engines = EngineManager.init(init.gpa, io, config_dir, init.environ_map);
    defer engines.deinit();
    StartupTiming.mark(&timing, .agent_engines);
    var app: Workbench = .{
        .allocator = init.gpa,
        .config = &config,
        .window = &window,
        .log = log,
        .log_level_runtime = &live_level,
        .log_level_pinned = level_choice.pinned,
        .io = io,
        .config_dir = config_dir,
        .locale_override = options.locale,
        .terminal_env = init.environ_map,
        .terminal_fixture = smoke,
        .terminal_font_source = .{ .text = &text, .arena = init.arena.allocator() },
        .recent = if (recent) |*projects| .{ .history = projects, .dir = config_dir } else null,
        .agent = .{ .env = if (smoke) null else init.environ_map, .config = config_dir },
        .language = .{ .runtime = if (smoke) null else .{
            .env = init.environ_map,
            .config = config_dir,
            .exe = exe_dir,
        } },
        .shell = .{
            .native_caption = config.editor.choice(settings.editor.WindowDecorations, .window_decorations, null) == .server,
            .locale = settings_projection.displayLocale(&config, options.locale),
            .recent_projects = if (recent) |*projects| projects.items() else &.{},
        },
        .engine_manager = &engines,
    };
    settings_log_viewer.installLogViewer(&app, logs, &log_memory);
    app.shell.showConversationWorkspace(&chat, &terminal);
    var model_services = ModelServices.init(init.gpa, io, config_dir);
    defer model_services.deinit();
    var providers: ProviderHost = .{ .service = &model_services };
    defer providers.deinit();
    app.model_services = &providers;
    app.partners = partner_settings.load(init.gpa, io, config_dir) catch blk: {
        app.shell.preferences.partners.save_failed = true;
        break :blk .{};
    };
    app.agent_home = agentHome(io, init.environ_map);
    app.shell.preferences.services = shell.ModelServices.init(init.gpa);
    app.shell.preferences.partners.default_backend = app.partners.default_backend;
    app.shell.preferences.partners.sources = app.partners.sources;
    app.shell.preferences.partners.engines = engines.rows;
    app.shell.preferences.partners.engine_management = true;
    providers.publish(&app.shell.preferences);
    StartupTiming.mark(&timing, .model_services);
    var extension_host = ExtensionHost.init(init.gpa, io, config_dir);
    defer extension_host.deinit();
    extension_host.discoverCatalog(init.arena.allocator(), exe_dir) catch {
        log.warn("app.extensions.catalog_unavailable", .{ .code = base.Code.storage });
    };
    app.extensions = &extension_host;
    extension_host.projectStartup(&app.shell.extensions, app.shell.locale, &config);
    StartupTiming.mark(&timing, .extensions);
    app.shell.setKeymap(config.keymap());
    app.shell.preferences.base_keymap = config.base_keymap;
    const startup_theme = config.configuredThemeName(system);
    app.shell.theme_picker.catalog = config.themeCatalog();
    app.shell.theme_picker.configured_name = startup_theme;
    app.shell.theme_picker.persist = !smoke or options.smoke_theme != null;
    app.applied_theme_name = startup_theme;
    app.shell.workspace.font_size = prefs.buffer_font_size;
    app.shell.workspace.syntax = prefs.syntax;
    settings_projection.projectAppearance(&app, prefs.buffer_font_size);
    settings_projection.projectTerminal(&app, prefs.buffer_font_size);
    settings_projection.projectGeneral(&app);
    @import("host/agents/agent_chat_host.zig").project(&app);
    var svg_cache = ui.SvgCache.init(init.gpa);
    defer svg_cache.deinit();
    StartupTiming.mark(&timing, .preferences);
    var icon_provider: file_icons.Provider = .{};
    icon_provider.defaults = file_icons.loadDefaults(init.arena.allocator()) catch blk: {
        log.warn("app.icons.defaults_unavailable", .{ .code = base.Code.internal });
        break :blk &.{};
    };
    app.shell.workspace.icons.cache = &svg_cache;
    app.shell.activity_icons = &svg_cache;
    chat.icons = &svg_cache;
    app.shell.preferences.partners.icons = &svg_cache;
    app.shell.preferences.services.?.icons = &svg_cache;
    app.icons = &icon_provider;
    app.shell.icon_picker.catalog = config.icon_catalog;
    app.shell.icon_picker.persist = !smoke or options.smoke_theme != null;
    app.shell.preferences.icon_themes = config.icon_catalog;
    _ = file_icons.sync(&app);
    StartupTiming.mark(&timing, .default_icons);
    try window.init(init.gpa, text.system(), ui.View.init(&app.shell, shell.Shell.view), .{
        .title = "Autocode",
        .size = if (options.capture != null)
            .{ .w = 1531, .h = 1000 }
        else
            .{ .w = 1280, .h = 840 },
        .theme = prefs.theme,
        .frameless = !app.shell.native_caption,
        .visible = !smoke,
        .gpu = if (smoke) null else .auto,
        .io = io,
        .log = log,
        .startup_observer = if (timing) |*t| t.observer() else null,
        .frame_hooks = .{
            .ptr = &app,
            .before = Workbench.beforeFrame,
            .after = Workbench.afterFrame,
            .painted = Workbench.painted,
            .settings_changed = settings_projection.settingsChanged,
            .allow_close = Workbench.allowClose,
            .before_destroy = Workbench.beforeDestroy,
            .files_dropped = if (smoke) null else @import("host/workspace/workspace_tree_host.zig").filesDropped,
        },
    });
    StartupTiming.mark(&timing, .window_init);
    app.native_settings = !smoke;
    app.shell.preferences.native = app.native_settings;
    // Frame state borrows capture entries until both app and window are torn down.
    var capture_tree: ?project.Snapshot = null;
    defer if (capture_tree) |*snapshot| snapshot.deinit();
    defer window.deinit();
    var listener: routing.Listener = .{};
    defer listener.deinit();
    defer app.deinit();
    defer window.destroy();
    defer if (!smoke) history.save(&chat) catch {
        chat.history_unavailable = true;
        log.warn("app.chat.history_save_failed", .{ .code = base.Code.storage });
    };
    app.editor.write_startup = !smoke;
    if (smoke) return startup_headless.run(&app, options, prefs.theme, init.arena.allocator(), &capture_tree);
    if (options.theme_pack) |id| try theme_pack.openPackPicker(&app, id);
    app.editor.write_startup = !routing.hasPeer(io, config_dir);
    if (listener.init(&window, io, config_dir)) |_| {
        app.window_routing = &listener;
    } else |_| log.warn("app.window.routing_unavailable", .{});
    app.updates = @import("autocode_update").Checker.init(init.gpa, io);
    StartupTiming.mark(&timing, .routing);
    app.startup_timing = if (timing) |*t| t else null;
    if (target) |value| {
        locations.apply(&app, value.kind, value.path);
    } else if (options.openPath() != null) {
        locations.invalid(&app);
    } else if (options.replay == null and options.theme_pack == null and options.open_behavior != .new_window) {
        editor_session.restore(&app);
        if (app.startup_timing) |t| {
            if (app.selected != null and app.shell.workspace_open and app.shell.active_tab == .workspace) {
                t.trackDocument(app.generation.value);
            }
        }
    }
    if (config.editor.flag(.terminal_starts_open, null)) {
        app.shell.terminal_open = true;
        if (@import("host/workspace/workspace_trust.zig").executionAllowed(&app)) terminal.status = .starting;
    }
    StartupTiming.mark(&timing, .restore_session);
    window.frameMeasured(if (app.startup_timing) |t| t.observer() else null);
    StartupTiming.mark(&timing, .first_frame);
    log.info("app.workbench.started", .{});
    StartupTiming.mark(&timing, .message_loop);
    window.run();
    log.info("app.workbench.closed", .{});
}

const LogLevel = struct { level: ?base.log.Level, invalid: bool = false, pinned: bool = false };

fn logLevel(override: ?[]const u8, configured: settings.General.LogLevel) LogLevel {
    const value = override orelse return .{ .level = configured };
    if (std.mem.eql(u8, value, "off")) return .{ .level = null, .pinned = true };
    return .{
        .level = std.meta.stringToEnum(base.log.Level, value) orelse return .{ .level = .info, .invalid = true, .pinned = true },
        .pinned = true,
    };
}

test "startup log level honors preference, environment override and invalid fallback" {
    const t = std.testing;
    try t.expectEqual(LogLevel{ .level = .info }, logLevel(null, .info));
    try t.expectEqual(LogLevel{ .level = .debug }, logLevel(null, .debug));
    try t.expectEqual(LogLevel{ .level = .warn }, logLevel(null, .warn));
    try t.expectEqual(LogLevel{ .level = .err }, logLevel(null, .err));
    try t.expectEqual(LogLevel{ .level = .warn, .pinned = true }, logLevel("warn", .debug));
    try t.expectEqual(LogLevel{ .level = null, .pinned = true }, logLevel("off", .debug));
    try t.expectEqual(LogLevel{ .level = .info, .invalid = true, .pinned = true }, logLevel("unknown", .debug));
}

fn agentHome(io: std.Io, env: *const std.process.Environ.Map) ?[]const u8 {
    const home = env.get("USERPROFILE") orelse return null;
    if (!std.Io.Dir.path.isAbsolute(home)) return null;
    const dir = std.Io.Dir.openDirAbsolute(io, home, .{}) catch return null;
    dir.close(io);
    return home;
}

fn loadReplay(chat: *shell.Conversation, gpa: std.mem.Allocator, io: std.Io, path: []const u8) !void {
    const dir = std.Io.Dir.cwd();
    const before = try dir.statFile(io, path, .{ .follow_symlinks = false });
    if (before.kind != .file) return error.NotRegularFile;
    if (before.size > shell.Conversation.max_replay_bytes) return error.LimitExceeded;
    const file = try dir.openFile(io, path, .{ .allow_directory = false, .follow_symlinks = false });
    defer file.close(io);
    if ((try file.stat(io)).kind != .file) return error.NotRegularFile;
    var buffer: [4096]u8 = undefined;
    var reader = file.reader(io, &buffer);
    const limit = std.Io.Limit.limited(shell.Conversation.max_replay_bytes);
    const bytes = try reader.interface.allocRemaining(gpa, limit);
    defer gpa.free(bytes);
    try chat.importCodex(bytes);
}

test {
    _ = @import("host/debugger/host.zig");
    _ = @import("host/tasks/embedded_tasks_host.zig");
    _ = @import("platform/windows/build/embedded.zig");
}
