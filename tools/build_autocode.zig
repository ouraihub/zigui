//! Register the Autocode workbench, tests, and Windows distribution.
const std = @import("std");

pub fn addWorkbench(
    b: *std.Build,
    release: @import("build_release.zig"),
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    ui: *std.Build.Module,
    base: *std.Build.Module,
    svg: *std.Build.Module,
    proc: *std.Build.Module,
    net: *std.Build.Module,
    model_services_view: *std.Build.Module,
    package_install: *std.Build.Module,
    package_install_view: *std.Build.Module,
    markdown: *std.Build.Module,
    toml: *std.Build.Module,
    suites: @import("build_test_policy.zig").Suites,
    check: *std.Build.Step,
) void {
    const all = suites.common;
    const stateless = b.modules.get("zigui_stateless").?;
    const agent_events = b.createModule(.{
        .root_source_file = b.path("app/autocode/agents/events.zig"),
        .target = target,
        .optimize = optimize,
    });
    const transcript = b.createModule(.{
        .root_source_file = b.path("app/autocode/agents/transcript/session.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zigui_markdown", .module = markdown },
            .{ .name = "autocode_agent_events", .module = agent_events },
        },
    });
    transcript.addImport("zigui_stateless", stateless);
    const provider = b.createModule(.{
        .root_source_file = b.path("app/autocode/provider/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "zigui_base", .module = base }, .{ .name = "zigui_net", .module = net } },
    });
    if (target.result.os.tag == .windows) {
        provider.linkSystemLibrary("crypt32", .{});
        provider.linkSystemLibrary("winhttp", .{});
    }
    const update = b.createModule(.{
        .root_source_file = b.path("app/autocode/features/update_check.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zigui_base", .module = base },
            .{ .name = "zigui_net", .module = net },
            .{ .name = "autocode_provider", .module = provider },
        },
    });
    const update_options = b.addOptions();
    update_options.addOption([]const u8, "version", release.version);
    update.addOptions("autocode_update_options", update_options);
    const locale = b.createModule(.{
        .root_source_file = b.path("app/autocode/i18n/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const project_contract = b.createModule(.{
        .root_source_file = b.path("app/autocode/contracts/project.zig"),
        .target = target,
        .optimize = optimize,
    });
    const project_patterns = b.createModule(.{
        .root_source_file = b.path("app/autocode/project/patterns.zig"),
        .target = target,
        .optimize = optimize,
    });
    const project = b.createModule(.{
        .root_source_file = b.path("app/autocode/project/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "zigui_base", .module = base }, .{ .name = "autocode_project_contract", .module = project_contract } },
    });
    project.addImport("autocode_project_patterns", project_patterns);
    const syntax = @import("build_syntax.zig").createModule(b, target, optimize);
    project.addImport("autocode_syntax", syntax);
    const highlight_span = b.createModule(.{
        .root_source_file = b.path("app/autocode/syntax/span.zig"),
        .target = target,
        .optimize = optimize,
    });
    syntax.addImport("autocode_highlight_span", highlight_span);
    const settings_contract = b.createModule(.{
        .root_source_file = b.path("app/autocode/contracts/settings.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "zigui_ui", .module = ui }, .{ .name = "autocode_highlight_span", .module = highlight_span }, .{ .name = "zigui_base", .module = base } },
    });
    const extensions = b.createModule(.{
        .root_source_file = b.path("app/autocode/extensions/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zigui_toml", .module = toml },
            .{ .name = "autocode_syntax", .module = syntax },
        },
    });
    const icons = b.createModule(.{
        .root_source_file = b.path("app/autocode/icons/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const settings = b.createModule(.{
        .root_source_file = b.path("app/autocode/settings/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zigui_ui", .module = ui },
            .{ .name = "zigui_svg", .module = svg },
            .{ .name = "autocode_extensions", .module = extensions },
            .{ .name = "autocode_icons", .module = icons },
            .{ .name = "autocode_settings_contract", .module = settings_contract },
        },
    });
    const language_contract = b.createModule(.{
        .root_source_file = b.path("app/autocode/contracts/language_service.zig"),
        .target = target,
        .optimize = optimize,
    });
    const terminal_contract = b.createModule(.{
        .root_source_file = b.path("app/autocode/contracts/terminal.zig"),
        .target = target,
        .optimize = optimize,
    });
    const debugger_contract = b.createModule(.{
        .root_source_file = b.path("app/autocode/contracts/debugger_trace.zig"),
        .target = target,
        .optimize = optimize,
    });
    const shell_options: std.Build.Module.CreateOptions = .{
        .root_source_file = b.path("app/autocode/shell/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zigui_ui", .module = ui },
            .{ .name = "zigui_base", .module = base },
            .{ .name = "autocode_i18n", .module = locale },
            .{ .name = "autocode_project_contract", .module = project_contract },
            .{ .name = "autocode_project_patterns", .module = project_patterns },
            .{ .name = "zigui_markdown", .module = markdown },
            .{ .name = "autocode_settings_contract", .module = settings_contract },
            .{ .name = "autocode_agent_events", .module = agent_events },
            .{ .name = "autocode_transcript", .module = transcript },
            .{ .name = "autocode_language_contract", .module = language_contract },
            .{ .name = "zigui_model_services_view", .module = model_services_view },
            .{ .name = "zigui_package_install_view", .module = package_install_view },
            .{ .name = "autocode_terminal_contract", .module = terminal_contract },
            .{ .name = "autocode_debugger_trace", .module = debugger_contract },
            .{ .name = "autocode_syntax", .module = syntax },
        },
    };
    // Only the local composition root supplies the unpublished diagram dependency.
    const external = b.pkg_hash.len != 0 and (b.option(
        bool,
        "external-diagram",
        "Expose the AutoCode shell for diagram injection by the parent build",
    ) orelse false);
    const shell = if (external) b.addModule("autocode_shell", shell_options) else blk: {
        const standalone = b.createModule(shell_options);
        standalone.addAnonymousImport("autocode_diagram", .{
            .root_source_file = b.path("app/autocode/shell/editor/markdown/diagram.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zigui_ui", .module = ui }},
        });
        break :blk standalone;
    };
    const test_workbench = b.step(
        "test-workbench",
        "Run workspace, project, settings and extension tests",
    );
    const update_tests = b.addRunArtifact(b.addTest(.{ .root_module = update }));
    b.step("test-autocode-update", "Test update checks with local metadata only").dependOn(&update_tests.step);
    test_workbench.dependOn(&update_tests.step);
    all.dependOn(&update_tests.step);
    const diagrams = b.addTest(.{ .root_module = shell, .filters = &.{"Agent Chat Markdown"} });
    b.step("test-autocode-mermaid", "Check Markdown including Mermaid fences, geometry and copy")
        .dependOn(&b.addRunArtifact(diagrams).step);
    const shell_unit = b.addTest(.{ .root_module = shell });
    check.dependOn(&shell_unit.step);
    const shell_tests = b.addRunArtifact(shell_unit);
    test_workbench.dependOn(&shell_tests.step);
    all.dependOn(&shell_tests.step);
    const project_run = suites.environment(project, .daily);
    const project_unit = project_run.producer.?;
    check.dependOn(&project_unit.step);
    test_workbench.dependOn(&project_run.step);
    for ([_]*std.Build.Module{ settings, extensions, icons, syntax, transcript }) |module| {
        const unit = b.addTest(.{ .root_module = module });
        check.dependOn(&unit.step);
        const tests = b.addRunArtifact(unit);
        if (module == transcript) b.step("test-autocode-transcript", "Check agent transcript lifecycle").dependOn(&tests.step);
        test_workbench.dependOn(&tests.step);
        all.dependOn(&tests.step);
    }
    b.step("test-autocode-shell", "Test the shell without backend implementations").dependOn(&shell_tests.step);
    const logging_tests = b.step("test-autocode-logging", "Test Autocode logging preferences, traces, and viewer");
    logging_tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = shell, .filters = &.{"log viewer"} })).step);
    logging_tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = settings, .filters = &.{"log preferences persist"} })).step);
    logging_tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = project_unit.root_module, .filters = &.{"workspace worker"} })).step);
    b.step("test-autocode-manage-menu", "Check the activity rail menu and its targets").dependOn(&b.addRunArtifact(b.addTest(.{
        .root_module = shell,
        .filters = &.{ "gear menu", "theme picker restores", "keymap tab reuses", "both menus open", "application menu takes" },
    })).step);
    const keymap_tests = b.step("test-autocode-keymap", "Check keymap editing, tab navigation and live overrides");
    keymap_tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = shell, .filters = &.{ "keymap tab", "keymap aligns" } })).step);
    keymap_tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = settings, .filters = &.{ "keymap edit moves", "context-local removal" } })).step);
    const chat_tests = b.step("test-autocode-agent-chat", "Check Agent Chat settings and conversation presentation");
    chat_tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = settings, .filters = &.{ "Agent Chat", "agent send shortcut" } })).step);
    chat_tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = shell, .filters = &.{ "Agent Chat", "local conversation submission", "streamed blocks and consent", "a recording renders", "live Markdown follows", "backend selection sends", "composer picker scopes", "managed default and explicit selection", "completion replaces only the token", "a long draft leaves the send button" } })).step);
    const search_tests = b.step("test-autocode-search", "Test search matching, document navigation, and file finder policies");
    search_tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = syntax, .filters = &.{"search matcher"} })).step);
    search_tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = project_unit.root_module, .filters = &.{ "workspace search", "search context", "scan policy", "workspace worker" } })).step);
    search_tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = shell, .filters = &.{ "file finder", "project search waits", "document search", "search seeds", "Markdown find", "live Markdown navigation", "search excerpt" } })).step);
    search_tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = settings, .filters = &.{"Search & Files settings"} })).step);
    const decoration_tests = b.step("test-autocode-window-decorations", "Check window decoration settings and caption controls");
    decoration_tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = shell, .filters = &.{ "system decoration", "client decoration", "Git branch picker" } })).step);
    decoration_tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = settings, .filters = &.{"window decoration preference"} })).step);
    decoration_tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = project_unit.root_module, .filters = &.{"Git worktree"} })).step);
    const panel_tests = b.step("test-autocode-panels", "Check panel settings, docking, and local Git status");
    panel_tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = settings, .filters = &.{"Panels settings"} })).step);
    panel_tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = project_unit.root_module, .filters = &.{ "Git panel reads", "Git writes", "project tree operations" } })).step);
    panel_tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = shell, .filters = &.{ "project panel", "project tree sorts", "project auto-reveal", "current file diagnostics", "configured search and debugger", "project search dock", "debugger deadline", "outline jumps", "outline groups", "outline dock", "LSP references show read-only excerpts", "Git grouping", "Git write review", "terminal docking", "comparison aligns", "live Markdown navigation" } })).step);
    const git_tests = b.step("test-autocode-version-control", "Check Git preferences, local history and diffs");
    git_tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = settings, .filters = &.{"Version Control settings"} })).step);
    git_tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = project_unit.root_module, .filters = &.{ "Git ", "workspace worker" } })).step);
    git_tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = shell, .filters = &.{ "Git ", "Version Control settings", "comparison aligns", "inline blame" } })).step);
    const debugger_tests = b.step("test-autocode-debugger", "Check Debugger settings and local DAP behavior");
    debugger_tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = settings, .filters = &.{"Debugger settings"} })).step);
    debugger_tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = shell, .filters = &.{ "Debugger settings", "debugger step", "debugger trace", "debugger deadline", "configured search and debugger", "debugger panel" } })).step);
    if (target.result.os.tag != .windows) return;
    const provider_tests = b.addRunArtifact(b.addTest(.{ .root_module = provider }));
    const provider_step = b.step("test-model-services", "Run model service configuration and discovery tests");
    provider_step.dependOn(&provider_tests.step);
    all.dependOn(&provider_tests.step);
    const model_services_contract = b.createModule(.{
        .root_source_file = b.path("app/autocode/contracts/model_services.zig"),
        .target = target,
        .optimize = optimize,
    });
    const model_services = b.createModule(.{
        .root_source_file = b.path("app/autocode/features/model_services/service.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "autocode_model_services_contract", .module = model_services_contract },
            .{ .name = "autocode_provider", .module = provider },
            .{ .name = "zigui_base", .module = base },
        },
    });
    const model_services_tests = b.addRunArtifact(b.addTest(.{ .root_module = model_services }));
    b.step("test-autocode-backend", "Run model-service use cases without a UI").dependOn(&model_services_tests.step);
    test_workbench.dependOn(&model_services_tests.step);
    all.dependOn(&model_services_tests.step);
    @import("build_agent_tests.zig").add(b, target, optimize, &.{
        .{ .name = "zigui_base", .module = base },
        .{ .name = "zigui_proc", .module = proc },
        .{ .name = "autocode_agent_events", .module = agent_events },
        .{ .name = "autocode_provider", .module = provider },
        .{ .name = "autocode_model_services_contract", .module = model_services_contract },
        .{ .name = "zigui_package_install", .module = package_install },
        .{ .name = "autocode_transcript", .module = transcript },
    }, proc, test_workbench, all, check);
    const vterm = @import("build_terminal_vt.zig").createModule(b, target, optimize);
    const terminal_unit = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("app/autocode/platform/windows/terminal/terminal.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zigui_base", .module = base },
            .{ .name = "zigui_proc", .module = proc },
            .{ .name = "autocode_settings_contract", .module = settings_contract },
            .{ .name = "autocode_terminal_contract", .module = terminal_contract },
            .{ .name = "vterm_c", .module = vterm },
        },
    }) });
    check.dependOn(&terminal_unit.step);
    const terminal_test = b.addRunArtifact(terminal_unit);
    const terminal_tests = b.step("test-autocode-terminal", "Exercise the Windows ConPTY terminal and its dock");
    terminal_tests.dependOn(&terminal_test.step);
    terminal_tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = shell, .filters = &.{ "terminal tabs keep", "terminal opens on demand", "terminal docking", "terminal blink", "terminal sends", "terminal copies", "scroll wheel fractions", "only explicit link clicks", "Windows Meta opt-in", "terminal prompt" } })).step);
    test_workbench.dependOn(&terminal_test.step);
    all.dependOn(&terminal_test.step);
    const host_unit = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("app/autocode/host/extensions/extension_host.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "autocode_extensions", .module = extensions },
            .{ .name = "autocode_settings", .module = settings },
            .{ .name = "autocode_shell", .module = shell },
            .{ .name = "autocode_i18n", .module = locale },
        },
    }) });
    check.dependOn(&host_unit.step);
    const host_test = b.addRunArtifact(host_unit);
    b.step("test-autocode-extensions", "Test extension installation and language queries").dependOn(&host_test.step);
    test_workbench.dependOn(&host_test.step);
    all.dependOn(&host_test.step);
    const lsp_tests = b.createModule(.{
        .root_source_file = b.path("app/autocode/lsp/tests.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zigui_proc", .module = proc },
            .{ .name = "zigui_base", .module = base },
            .{ .name = "autocode_language_contract", .module = language_contract },
            .{ .name = "autocode_settings", .module = settings },
        },
    });
    lsp_tests.addImport("zigui_stateless", stateless);
    const lsp_test = suites.environment(lsp_tests, .daily);
    check.dependOn(&lsp_test.producer.?.step);
    logging_tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = lsp_tests, .filters = &.{"LSP tracing"} })).step);
    panel_tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = lsp_tests, .filters = &.{"document symbols"} })).step);
    test_workbench.dependOn(&lsp_test.step);
    b.step("test-autocode-lsp", "Check language service sessions and requests").dependOn(&lsp_test.step);
    const panic_log = b.createModule(.{
        .root_source_file = b.path("app/autocode/platform/windows/logging/panic_log.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zigui_base", .module = base }},
    });
    const panic_peer = b.addExecutable(.{ .name = "panic-log-peer", .root_module = b.createModule(.{
        .root_source_file = b.path("tests/proc/panic_log_peer.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "autocode_panic_log", .module = panic_log }, .{ .name = "zigui_base", .module = base } },
    }) });
    const panic_options = b.addOptions();
    panic_options.addOptionPath("peer", panic_peer.getEmittedBin());
    const panic_test = b.createModule(.{
        .root_source_file = b.path("tests/proc/panic_log_test.zig"),
        .target = target,
        .optimize = optimize,
    });
    panic_test.addOptions("panic_log_options", panic_options);
    const run_panic_test = b.addRunArtifact(b.addTest(.{ .root_module = panic_test }));
    b.step("test-autocode-panic-log", "Verify the Windows panic log in an isolated process").dependOn(&run_panic_test.step);
    test_workbench.dependOn(&run_panic_test.step);
    logging_tests.dependOn(&run_panic_test.step);
    all.dependOn(&run_panic_test.step);
    const exe = b.addExecutable(.{ .name = "autocode", .root_module = b.createModule(.{
        .root_source_file = b.path("app/autocode/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zigui_ui", .module = ui },
            .{ .name = "zigui_base", .module = base },
            .{ .name = "autocode_i18n", .module = locale },
            .{ .name = "autocode_project", .module = project },
            .{ .name = "autocode_project_contract", .module = project_contract },
            .{ .name = "zigui_net", .module = net },
            .{ .name = "autocode_settings_contract", .module = settings_contract },
            .{ .name = "autocode_shell", .module = shell },
            .{ .name = "autocode_settings", .module = settings },
            .{ .name = "autocode_extensions", .module = extensions },
            .{ .name = "zigui_markdown", .module = markdown },
            .{ .name = "zigui_svg", .module = svg },
            .{ .name = "zigui_proc", .module = proc },
            .{ .name = "autocode_agent_events", .module = agent_events },
            .{ .name = "autocode_transcript", .module = transcript },
            .{ .name = "autocode_provider", .module = provider },
            .{ .name = "autocode_update", .module = update },
            .{ .name = "zigui_model_services_view", .module = model_services_view },
            .{ .name = "autocode_model_services_contract", .module = model_services_contract },
            .{ .name = "autocode_model_services", .module = model_services },
            .{ .name = "zigui_package_install", .module = package_install },
            .{ .name = "autocode_language_contract", .module = language_contract },
            .{ .name = "autocode_terminal_contract", .module = terminal_contract },
            .{ .name = "autocode_debugger_trace", .module = debugger_contract },
            .{ .name = "vterm_c", .module = vterm },
        },
    }) });
    exe.root_module.addImport("zigui_stateless", stateless);
    const embedded_lifecycle = b.createModule(.{
        .root_source_file = b.path("app/autocode/platform/windows/build/lifecycle.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "zigui_stateless", .module = stateless }, .{ .name = "autocode_shell", .module = shell } },
    });
    exe.root_module.addImport("autocode_embedded_lifecycle", embedded_lifecycle);
    @import("build_default_icons.zig").add(b, exe.root_module);
    exe.root_module.linkSystemLibrary("ws2_32", .{});
    exe.root_module.linkSystemLibrary("iphlpapi", .{});
    exe.root_module.linkSystemLibrary("ole32", .{});
    exe.root_module.linkSystemLibrary("shlwapi", .{});
    exe.root_module.linkSystemLibrary("advapi32", .{});
    exe.root_module.addWin32ResourceFile(.{ .file = release.resource });
    const icon_dir = "app/autocode/platform/windows/";
    exe.root_module.addWin32ResourceFile(.{
        .file = b.path(icon_dir ++ "autocode.rc"),
        .include_paths = &.{b.path(icon_dir)},
    });
    b.step("test-autocode-agent-plan", "Check explicit agent plans and workspace authorization").dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = exe.root_module, .filters = &.{"agent plan"} })).step);
    const location_test = suites.environment(exe.root_module, .desktop);
    check.dependOn(&location_test.producer.?.step);
    check.dependOn(&exe.step);
    test_workbench.dependOn(&location_test.step);
    b.step("test-autocode-integration", "Run desktop composition and adapter tests").dependOn(&location_test.step);
    const startup_tests = b.addRunArtifact(b.addTest(.{ .root_module = exe.root_module, .filters = &.{
        "startup timing",                      "recording the first recent project",  "restoring a session skips",                     "last workspace remains",
        "workspace worker restores a preview", "workspace worker refreshes the tree", "workspace worker reports a real model failure", "file selection reuses a project",
        "workspace drafts survive",
    } }));
    b.step("test-autocode-startup-timing", "Test startup timing and session persistence").dependOn(&startup_tests.step);
    const icon_tests = b.addRunArtifact(b.addTest(.{ .root_module = exe.root_module, .filters = &.{"embedded default icons"} }));
    const test_icons = b.step("test-autocode-icons", "Test the shipped default icons and themed tree rendering");
    test_icons.dependOn(&icon_tests.step);
    test_icons.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = shell, .filters = &.{"themed tree icons"} })).step);
    logging_tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = exe.root_module, .filters = &.{ "startup log level", "log viewer", "trace console", "operation log", "file selection reuses", "workspace drafts survive" } })).step);
    const embedded_tests = b.addRunArtifact(b.addTest(.{ .root_module = exe.root_module, .filters = &.{ "embedded tasks", "embedded build" } }));
    const embedded_lifecycle_tests = b.addRunArtifact(b.addTest(.{ .root_module = embedded_lifecycle, .filters = &.{"embedded lifecycle"} }));
    embedded_tests.step.dependOn(&embedded_lifecycle_tests.step);
    const embedded_step = b.step("test-autocode-embedded", "Check local embedded build tasks");
    embedded_step.dependOn(&embedded_tests.step);
    embedded_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = shell, .filters = &.{"embedded review"} })).step);
    provider_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = exe.root_module, .filters = &.{ "provider avatar", "Git avatar PNG", "Git avatar JPEG", "invalid inline endpoint", "copying an inline endpoint", "saved key shortcuts", "route editor saves" } })).step);
    terminal_tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = exe.root_module, .filters = &.{ "restricted project browses", "terminal only accepts" } })).step);
    keymap_tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = exe.root_module, .filters = &.{ "keymap settings hands off", "preferences file preserves", "workspace drafts survive" } })).step);
    chat_tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = exe.root_module, .filters = &.{"local chat history"} })).step);
    panel_tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = exe.root_module, .filters = &.{"file selection reuses a project"} })).step);
    debugger_tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = exe.root_module, .filters = &.{ "Debugger settings", "debugger step", "debugger trace", "debugger breakpoints", "debugger TCP", "debugger lifecycle", "debugger inspection", "debug target", "reject reverse requests", "catalog ", "attach " } })).step);
    git_tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = exe.root_module, .filters = &.{ "Git remote", "Git avatar" } })).step);
    exe.subsystem = .windows;
    b.getInstallStep().dependOn(&b.addInstallArtifact(exe, .{
        .dest_dir = .{ .override = .prefix },
        .pdb_dir = .disabled,
    }).step);
    b.installDirectory(.{
        .source_dir = b.path("examples/extensions/catppuccin"),
        .install_dir = .prefix,
        .install_subdir = "catalog/catppuccin",
        .include_extensions = &.{ "extension.toml", "LICENSE", ".json" },
    });
    b.installDirectory(.{
        .source_dir = b.path("examples/extensions/zig"),
        .install_dir = .prefix,
        .install_subdir = "catalog/zig",
        .include_extensions = &.{ ".toml", ".scm", "LICENSE" },
    });
    b.installDirectory(.{
        .source_dir = b.path("examples/extensions/platformio"),
        .install_dir = .prefix,
        .install_subdir = "catalog/platformio",
        .include_extensions = &.{ ".toml", ".scm", "LICENSE" },
    });
    for ([_][]const u8{ "c-cpp", "csharp", "python", "typescript", "css", "svelte", "tailwindcss", "astro" }) |id| b.installDirectory(.{
        .source_dir = b.path(b.fmt("examples/extensions/{s}", .{id})),
        .install_dir = .prefix,
        .install_subdir = b.fmt("catalog/{s}", .{id}),
        .include_extensions = &.{ ".toml", ".scm", "LICENSE" },
    });
    b.installFile("examples/extensions/keil-task-in-autocode/extension.toml", "catalog/keil-task-in-autocode/extension.toml");
    b.installDirectory(.{
        .source_dir = b.path("examples/extensions/catppuccin-icons"),
        .install_dir = .prefix,
        .install_subdir = "catalog/catppuccin-icons",
        .include_extensions = &.{ "extension.toml", "LICENSE", ".json", ".svg" },
    });
    const run = b.addRunArtifact(exe);
    run.setCwd(b.path("."));
    run.addPassthruArgs();
    b.step("workbench", "Open the Autocode workspace").dependOn(&run.step);

    const extension_cli = b.addExecutable(.{
        .name = "autocode-extensions",
        .root_module = b.createModule(.{
            .root_source_file = b.path("app/autocode/startup/extension_cli.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "autocode_settings", .module = settings },
                .{ .name = "autocode_extensions", .module = extensions },
            },
        }),
    });
    extension_cli.subsystem = .console;
    extension_cli.root_module.addWin32ResourceFile(.{ .file = release.resource });
    check.dependOn(&extension_cli.step);
    b.getInstallStep().dependOn(&b.addInstallArtifact(extension_cli, .{
        .dest_dir = .{ .override = .prefix },
        .pdb_dir = .disabled,
    }).step);
}
