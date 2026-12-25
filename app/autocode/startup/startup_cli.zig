//! Autocode startup flags. Options borrow argument bytes from the caller.
const std = @import("std");
const Locale = @import("autocode_i18n").Locale;
const General = @import("autocode_settings_contract").General;

pub const CaptureView = enum {
    workbench,
    menu,
    file_menu,
    theme,
    keymap,
    settings,
    general_settings,
    logs_settings,
    appearance_settings,
    editor_settings,
    languages_tools_settings,
    search_files_settings,
    window_layout_settings,
    panels_settings,
    debugger_settings,
    version_control_settings,
    agent_chat_settings,
    keymap_settings,
    extensions,
    model_services,
    model_picker,
    chat_model_picker,
    model_settings,
    route_settings,
    coding_partners,
    terminal_settings,
    terminal,
};
pub const ThemeAction = union(enum) { import: []const u8, install: []const u8 };

pub const Options = struct {
    smoke: bool = false,
    config_dir: ?[]const u8 = null,
    workspace: ?[]const u8 = null,
    agent_plan: ?[]const u8 = null,
    agent_result: ?[]const u8 = null,
    location: ?[]const u8 = null,
    open_behavior: ?General.Open = null,
    locale: ?Locale = null,
    capture: ?[]const u8 = null,
    capture_view: CaptureView = .workbench,
    replay: ?[]const u8 = null,
    theme_pack: ?[]const u8 = null,
    smoke_theme: ?ThemeAction = null,

    pub fn openPath(self: Options) ?[]const u8 {
        return self.workspace orelse self.location;
    }

    /// Launch modes that change the window itself must not be sent as path requests.
    pub fn canRoute(self: Options) bool {
        return self.agent_plan == null and !self.smoke and self.capture == null and self.replay == null and
            self.theme_pack == null and self.locale == null;
    }

    pub fn parse(args: []const [:0]const u8) error{InvalidArgument}!Options {
        var result: Options = .{};
        var positional_only = false;
        var i: usize = 1;
        while (i < args.len) : (i += 1) {
            if (positional_only) {
                if (result.openPath() != null or args[i].len == 0) return error.InvalidArgument;
                result.location = args[i];
            } else if (std.mem.eql(u8, args[i], "--")) {
                if (i + 1 == args.len) return error.InvalidArgument;
                positional_only = true;
            } else if (std.mem.eql(u8, args[i], "--new-window") or std.mem.eql(u8, args[i], "--reuse-window")) {
                if (result.open_behavior != null) return error.InvalidArgument;
                result.open_behavior = if (std.mem.eql(u8, args[i], "--new-window")) .new_window else .existing_window;
            } else if (std.mem.eql(u8, args[i], "--hidden-smoke") and !result.smoke) {
                result.smoke = true;
            } else if ((std.mem.eql(u8, args[i], "--capture-workbench") or
                std.mem.eql(u8, args[i], "--capture-menu") or
                std.mem.eql(u8, args[i], "--capture-file-menu") or
                std.mem.eql(u8, args[i], "--capture-theme") or
                std.mem.eql(u8, args[i], "--capture-keymap") or
                std.mem.eql(u8, args[i], "--capture-settings") or
                std.mem.eql(u8, args[i], "--capture-general-settings") or
                std.mem.eql(u8, args[i], "--capture-logs-settings") or
                std.mem.eql(u8, args[i], "--capture-appearance-settings") or
                std.mem.eql(u8, args[i], "--capture-editor-settings") or
                std.mem.eql(u8, args[i], "--capture-languages-tools-settings") or
                std.mem.eql(u8, args[i], "--capture-search-files-settings") or
                std.mem.eql(u8, args[i], "--capture-window-layout-settings") or
                std.mem.eql(u8, args[i], "--capture-panels-settings") or
                std.mem.eql(u8, args[i], "--capture-debugger-settings") or
                std.mem.eql(u8, args[i], "--capture-version-control-settings") or
                std.mem.eql(u8, args[i], "--capture-agent-chat-settings") or
                std.mem.eql(u8, args[i], "--capture-keymap-settings") or
                std.mem.eql(u8, args[i], "--capture-model-services") or
                std.mem.eql(u8, args[i], "--capture-model-picker") or
                std.mem.eql(u8, args[i], "--capture-chat-model-picker") or
                std.mem.eql(u8, args[i], "--capture-model-settings") or
                std.mem.eql(u8, args[i], "--capture-route-settings") or
                std.mem.eql(u8, args[i], "--capture-coding-partners") or
                std.mem.eql(u8, args[i], "--capture-terminal-settings") or
                std.mem.eql(u8, args[i], "--capture-terminal") or
                std.mem.eql(u8, args[i], "--capture-extensions")) and result.capture == null and
                i + 1 < args.len and pathOperand(args[i + 1]))
            {
                result.capture_view = if (std.mem.eql(u8, args[i], "--capture-menu"))
                    .menu
                else if (std.mem.eql(u8, args[i], "--capture-file-menu"))
                    .file_menu
                else if (std.mem.eql(u8, args[i], "--capture-theme"))
                    .theme
                else if (std.mem.eql(u8, args[i], "--capture-keymap"))
                    .keymap
                else if (std.mem.eql(u8, args[i], "--capture-model-services"))
                    .model_services
                else if (std.mem.eql(u8, args[i], "--capture-model-picker"))
                    .model_picker
                else if (std.mem.eql(u8, args[i], "--capture-chat-model-picker"))
                    .chat_model_picker
                else if (std.mem.eql(u8, args[i], "--capture-model-settings"))
                    .model_settings
                else if (std.mem.eql(u8, args[i], "--capture-route-settings"))
                    .route_settings
                else if (std.mem.eql(u8, args[i], "--capture-coding-partners"))
                    .coding_partners
                else if (std.mem.eql(u8, args[i], "--capture-terminal-settings"))
                    .terminal_settings
                else if (std.mem.eql(u8, args[i], "--capture-terminal"))
                    .terminal
                else if (std.mem.eql(u8, args[i], "--capture-settings"))
                    .settings
                else if (std.mem.eql(u8, args[i], "--capture-general-settings"))
                    .general_settings
                else if (std.mem.eql(u8, args[i], "--capture-logs-settings"))
                    .logs_settings
                else if (std.mem.eql(u8, args[i], "--capture-appearance-settings"))
                    .appearance_settings
                else if (std.mem.eql(u8, args[i], "--capture-editor-settings"))
                    .editor_settings
                else if (std.mem.eql(u8, args[i], "--capture-languages-tools-settings"))
                    .languages_tools_settings
                else if (std.mem.eql(u8, args[i], "--capture-search-files-settings"))
                    .search_files_settings
                else if (std.mem.eql(u8, args[i], "--capture-window-layout-settings"))
                    .window_layout_settings
                else if (std.mem.eql(u8, args[i], "--capture-panels-settings"))
                    .panels_settings
                else if (std.mem.eql(u8, args[i], "--capture-debugger-settings"))
                    .debugger_settings
                else if (std.mem.eql(u8, args[i], "--capture-version-control-settings"))
                    .version_control_settings
                else if (std.mem.eql(u8, args[i], "--capture-agent-chat-settings"))
                    .agent_chat_settings
                else if (std.mem.eql(u8, args[i], "--capture-keymap-settings"))
                    .keymap_settings
                else if (std.mem.eql(u8, args[i], "--capture-extensions"))
                    .extensions
                else
                    .workbench;
                i += 1;
                result.capture = args[i];
            } else if (std.mem.eql(u8, args[i], "--config-dir") and result.config_dir == null and
                i + 1 < args.len and pathOperand(args[i + 1]))
            {
                i += 1;
                result.config_dir = args[i];
            } else if (std.mem.eql(u8, args[i], "--theme-pack") and result.theme_pack == null and
                i + 1 < args.len and pathOperand(args[i + 1]))
            {
                i += 1;
                result.theme_pack = args[i];
            } else if ((std.mem.eql(u8, args[i], "--smoke-import-theme") or
                std.mem.eql(u8, args[i], "--smoke-install-theme")) and
                result.smoke_theme == null and i + 1 < args.len and pathOperand(args[i + 1]))
            {
                const install = std.mem.eql(u8, args[i], "--smoke-install-theme");
                i += 1;
                result.smoke_theme = if (install) .{ .install = args[i] } else .{ .import = args[i] };
            } else if (std.mem.eql(u8, args[i], "--workspace") and result.openPath() == null and
                i + 1 < args.len and std.Io.Dir.path.isAbsolute(args[i + 1]))
            {
                i += 1;
                result.workspace = args[i];
            } else if (std.mem.eql(u8, args[i], "--agent-plan") and result.agent_plan == null and
                i + 1 < args.len and pathOperand(args[i + 1]))
            {
                i += 1;
                result.agent_plan = args[i];
            } else if (std.mem.eql(u8, args[i], "--agent-result") and result.agent_result == null and
                i + 1 < args.len and pathOperand(args[i + 1]))
            {
                i += 1;
                result.agent_result = args[i];
            } else if (std.mem.eql(u8, args[i], "--replay-codex") and result.replay == null and
                i + 1 < args.len and pathOperand(args[i + 1]))
            {
                i += 1;
                result.replay = args[i];
            } else if (std.mem.eql(u8, args[i], "--locale") and result.locale == null and
                i + 1 < args.len)
            {
                i += 1;
                result.locale = Locale.parse(args[i]) orelse return error.InvalidArgument;
            } else if (args[i].len != 0 and args[i][0] != '-' and result.openPath() == null) {
                // std.process already decoded Windows quoting, including spaces/backslashes.
                result.location = args[i];
            } else return error.InvalidArgument;
        }
        if (result.agent_plan != null or result.agent_result != null) {
            if (result.agent_plan == null or result.agent_result == null or result.workspace == null or result.config_dir == null or
                result.open_behavior != null or result.capture != null or result.replay != null or result.smoke or
                result.theme_pack != null or result.smoke_theme != null or result.locale != null) return error.InvalidArgument;
        }
        if (result.smoke_theme != null and (!result.smoke or result.config_dir == null or
            result.theme_pack != null or result.capture != null)) return error.InvalidArgument;
        if (result.theme_pack != null and result.capture != null and
            result.capture_view != .theme) return error.InvalidArgument;
        return result;
    }
};

test "capture flags select one view and require a path" {
    const cases = .{
        .{ "--capture-workbench", .workbench },
        .{ "--capture-menu", .menu },
        .{ "--capture-file-menu", .file_menu },
        .{ "--capture-theme", .theme },
        .{ "--capture-keymap", .keymap },
        .{ "--capture-settings", .settings },
        .{ "--capture-general-settings", .general_settings },
        .{ "--capture-logs-settings", .logs_settings },
        .{ "--capture-appearance-settings", .appearance_settings },
        .{ "--capture-editor-settings", .editor_settings },
        .{ "--capture-languages-tools-settings", .languages_tools_settings },
        .{ "--capture-search-files-settings", .search_files_settings },
        .{ "--capture-window-layout-settings", .window_layout_settings },
        .{ "--capture-panels-settings", .panels_settings },
        .{ "--capture-debugger-settings", .debugger_settings },
        .{ "--capture-version-control-settings", .version_control_settings },
        .{ "--capture-agent-chat-settings", .agent_chat_settings },
        .{ "--capture-keymap-settings", .keymap_settings },
        .{ "--capture-extensions", .extensions },
        .{ "--capture-model-services", .model_services },
        .{ "--capture-model-picker", .model_picker },
        .{ "--capture-chat-model-picker", .chat_model_picker },
        .{ "--capture-model-settings", .model_settings },
        .{ "--capture-route-settings", .route_settings },
        .{ "--capture-coding-partners", .coding_partners },
        .{ "--capture-terminal-settings", .terminal_settings },
        .{ "--capture-terminal", .terminal },
    };
    inline for (cases) |case| {
        const options = try Options.parse(&.{ "autocode", case[0], "frame.png" });
        try std.testing.expectEqual(@as(CaptureView, case[1]), options.capture_view);
        try std.testing.expectEqualStrings("frame.png", options.capture.?);
        try std.testing.expectError(error.InvalidArgument, Options.parse(&.{ "autocode", case[0] }));
        try std.testing.expectError(error.InvalidArgument, Options.parse(&.{ "autocode", case[0], "" }));
    }
    try std.testing.expectError(error.InvalidArgument, Options.parse(&.{ "autocode", "--capture-theme", "theme.png", "--capture-menu", "menu.png" }));
}

test "persistent extension smoke requires an explicit config and no capture or theme pack" {
    for ([_][:0]const u8{ "--smoke-import-theme", "--smoke-install-theme" }) |flag| {
        const options = try Options.parse(&.{ "autocode", flag, "pack", "--config-dir", "fixture", "--hidden-smoke" });
        const expected: std.meta.Tag(ThemeAction) = if (std.mem.eql(u8, flag, "--smoke-import-theme")) .import else .install;
        try std.testing.expectEqual(expected, std.meta.activeTag(options.smoke_theme.?));
        try std.testing.expectEqualStrings("fixture", options.config_dir.?);
        try std.testing.expectError(error.InvalidArgument, Options.parse(&.{ "autocode", flag, "pack", "--hidden-smoke" }));
        try std.testing.expectError(error.InvalidArgument, Options.parse(&.{ "autocode", flag, "pack", "--config-dir", "fixture" }));
        try std.testing.expectError(error.InvalidArgument, Options.parse(&.{ "autocode", flag, "pack", "--config-dir", "fixture", "--hidden-smoke", "--capture-theme", "frame.png" }));
        try std.testing.expectError(error.InvalidArgument, Options.parse(&.{ "autocode", flag, "pack", "--config-dir", "fixture", "--hidden-smoke", "--theme-pack", "other" }));
    }
    _ = try Options.parse(&.{ "autocode", "--theme-pack", "pack", "--capture-theme", "frame.png" });
    try std.testing.expectError(error.InvalidArgument, Options.parse(&.{ "autocode", "--theme-pack", "pack", "--capture-workbench", "frame.png" }));
}

test "startup options retain path and locale validation" {
    const workspace = if (@import("builtin").os.tag == .windows) "C:\\workspace" else "/workspace";
    const options = try Options.parse(&.{
        "autocode",       "--workspace",         workspace,   "--replay-codex", "chat.jsonl", "--locale", "ZH-cn",
        "--hidden-smoke", "--capture-workbench", "frame.png",
    });
    try std.testing.expectEqualStrings(workspace, options.workspace.?);
    try std.testing.expectEqualStrings("chat.jsonl", options.replay.?);
    try std.testing.expectEqual(Locale.zh_cn, options.locale.?);
    try std.testing.expect(options.smoke);
    try std.testing.expectEqualStrings("frame.png", options.capture.?);

    const invalid: []const []const [:0]const u8 = &.{
        &.{ "autocode", "--workspace", "relative" },
        &.{ "autocode", "--locale", "unknown" },
        &.{ "autocode", "--locale", "en", "--locale", "zh-CN" },
        &.{ "autocode", "--replay-codex", "" },
        &.{ "autocode", "--config-dir", "" },
        &.{ "autocode", "--theme-pack", "" },
        &.{ "autocode", "--hidden-smoke", "--hidden-smoke" },
        &.{ "autocode", "--unknown" },
    };
    for (invalid) |args| try std.testing.expectError(error.InvalidArgument, Options.parse(args));
}

test "positional paths retain decoded spaces and do not swallow flags" {
    const t = std.testing;
    const options = try Options.parse(&.{ "autocode", "--config-dir", "config", "a path/甲.txt", "--reuse-window" });
    try t.expectEqualStrings("a path/甲.txt", options.openPath().?);
    try t.expectEqual(General.Open.existing_window, options.open_behavior.?);
    try t.expect(options.canRoute());
    const new = try Options.parse(&.{ "autocode", "--new-window", "--", "--filename" });
    try t.expectEqualStrings("--filename", new.openPath().?);
    try t.expectEqual(General.Open.new_window, new.open_behavior.?);
    try t.expectError(error.InvalidArgument, Options.parse(&.{ "autocode", "one", "two" }));
    try t.expectError(error.InvalidArgument, Options.parse(&.{ "autocode", "--new-window", "--reuse-window" }));
    try t.expect(!(try Options.parse(&.{ "autocode", "--hidden-smoke" })).canRoute());
    try t.expectError(error.InvalidArgument, Options.parse(&.{ "autocode", "--config-dir", "--reuse-window", "project" }));
    try t.expectError(error.InvalidArgument, Options.parse(&.{ "autocode", "--capture-settings", "--new-window" }));
}

test "agent plan requires explicit input, output, workspace and config and cannot route to a window" {
    const t = std.testing;
    const root = if (@import("builtin").os.tag == .windows) "C:\\repo" else "/repo";
    const args = [_][:0]const u8{ "autocode", "--agent-plan", "tasks.json", "--agent-result", "out.json", "--workspace", root, "--config-dir", "cfg" };
    try t.expect(!(try Options.parse(&args)).canRoute());
    for ([_]usize{ 1, 3, 5, 7 }) |skip| {
        var partial: [args.len - 2][:0]const u8 = undefined;
        @memcpy(partial[0..skip], args[0..skip]);
        @memcpy(partial[skip..], args[skip + 2 ..]);
        try t.expectError(error.InvalidArgument, Options.parse(&partial));
    }
    try t.expectError(error.InvalidArgument, Options.parse(&(args ++ .{"--hidden-smoke"})));
    try t.expectError(error.InvalidArgument, Options.parse(&(args ++ .{"--reuse-window"})));
    try t.expectError(error.InvalidArgument, Options.parse(&(args ++ .{ "--agent-plan", "other.json" })));
}

fn pathOperand(arg: []const u8) bool {
    return arg.len != 0 and !std.mem.startsWith(u8, arg, "--");
}
