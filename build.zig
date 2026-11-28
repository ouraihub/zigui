//! zigui: one build for every package. Each package is a module that imports only the modules
//! declared here, which is how the dependency direction in docs/02-概要设计.md is enforced.
const std = @import("std");
const Translator = @import("translate_c").Translator;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const base = b.addModule("zigui_base", .{
        .root_source_file = b.path("pkg/base/src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const svg = b.addModule("zigui_svg", .{
        .root_source_file = b.path("pkg/svg/src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const ui = b.addModule("zigui_ui", .{
        .root_source_file = b.path("pkg/ui/src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zigui_base", .module = base },
            .{ .name = "zigui_svg", .module = svg },
        },
    });
    const svg_tests = b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/svg/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zigui_svg", .module = svg }},
    }) }));
    // The reference icon set lives outside the build graph.
    svg_tests.has_side_effects = true;
    b.step("test-svg", "Run the standalone SVG icon renderer tests").dependOn(&svg_tests.step);
    const svg_unit = b.addRunArtifact(b.addTest(.{ .root_module = svg }));

    const snapshot_update = b.option(
        bool,
        "snapshot-update",
        "Overwrite snapshot baselines with this run's pictures",
    ) orelse false;
    const test_options = b.addOptions();
    // Scene tests run from the build root; snapshot paths are relative to it.
    test_options.addOption([]const u8, "snapshot_dir", "tests/snapshots");
    test_options.addOption(bool, "snapshot_update", snapshot_update);

    const test_step = b.step("test", "Run every windowless test");
    const test_base = b.step("test-base", "Run the base package's tests");
    const test_ui = b.step("test-ui", "Run the ui package's tests");

    const base_unit = b.addRunArtifact(b.addTest(.{ .root_module = base }));
    test_base.dependOn(&base_unit.step);

    // B01: a log field that may carry user data must not compile.
    const compile_fail = b.step("test-compile-fail", "Check that unsafe log fields do not compile");
    const cf = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "test",
        "--dep",
        "zigui_base",
        "-Mroot=tests/compile_fail/log_string.zig",
        "-Mzigui_base=pkg/base/src/root.zig",
    });
    cf.setCwd(b.path("."));
    cf.expectExitCode(1);
    cf.expectStdErrMatch("which may carry user data");
    cf.has_side_effects = true;
    compile_fail.dependOn(&cf.step);
    test_step.dependOn(&cf.step);
    test_step.dependOn(&base_unit.step);
    test_step.dependOn(&svg_tests.step);
    test_step.dependOn(&svg_unit.step);
    @import("tools/build_wasm.zig").addWasmTests(b, target, optimize, test_step);
    const proc = b.addModule("zigui_proc", .{
        .root_source_file = b.path("pkg/proc/src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    addSupportTests(b, target, optimize, base, proc, test_step);
    addWorkbench(b, target, optimize, ui, base, svg, proc, test_step);

    const counter = b.createModule(.{
        .root_source_file = b.path("examples/counter.zig"),
        .imports = &.{.{ .name = "zigui_ui", .module = ui }},
    });
    const gallery = b.createModule(.{
        .root_source_file = b.path("examples/controls.zig"),
        .imports = &.{.{ .name = "zigui_ui", .module = ui }},
    });
    const deps: ToolDeps = .{
        .target = target,
        .optimize = optimize,
        .ui = ui,
        .base = base,
        .counter = counter,
        .gallery = gallery,
    };
    _ = addTool(b, "snapshot", "Render the counter example to a PNG (args after --)", deps);
    _ = addTool(b, "bench", "Time frames of the counter and a 1,000-row list", deps);
    if (target.result.os.tag == .windows) {
        const demo = addTool(b, "demo", "Open the controls and IME demo", deps);
        demo.subsystem = .windows;
        demo.root_module.addImport("autocode_runtime_dirs", b.createModule(.{
            .root_source_file = b.path("app/autocode/runtime_dirs.zig"),
            .target = target,
            .optimize = optimize,
        }));
        const install_demo = b.addInstallArtifact(demo, .{ .dest_sub_path = "zigui-demo.exe" });
        b.getInstallStep().dependOn(&install_demo.step);
    }
    const ui_unit = b.addRunArtifact(b.addTest(.{ .root_module = ui }));
    const ui_scenes = b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/ui/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zigui_ui", .module = ui },
            .{ .name = "zigui_base", .module = base },
            .{ .name = "test_options", .module = test_options.createModule() },
            .{ .name = "gallery", .module = gallery },
        },
    }) }));
    ui_scenes.setCwd(b.path("."));
    // Snapshot baselines change outside the build graph; always compare them again.
    ui_scenes.has_side_effects = true;
    for ([_]*std.Build.Step{ test_step, test_ui }) |step| {
        step.dependOn(&ui_unit.step);
        step.dependOn(&ui_scenes.step);
    }

    // System fonts, hidden windows and GPU readback: Windows only, not in `test`.
    const test_native = b.step("test-native", "Run DirectWrite, Win32 and D3D11 tests");
    if (target.result.os.tag == .windows) {
        const native = b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path("tests/windows/root.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zigui_ui", .module = ui },
                .{ .name = "zigui_base", .module = base },
                .{ .name = "test_options", .module = test_options.createModule() },
            },
        }) }));
        native.setCwd(b.path("."));
        native.has_side_effects = true;
        test_native.dependOn(&native.step);
    }
}

fn addWorkbench(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    ui: *std.Build.Module,
    base: *std.Build.Module,
    svg: *std.Build.Module,
    proc: *std.Build.Module,
    all: *std.Build.Step,
) void {
    const markdown = b.addModule("zigui_markdown", .{
        .root_source_file = b.path("pkg/markdown/src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const markdown_tests = b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/markdown/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zigui_markdown", .module = markdown }},
    }) }));
    b.step("test-markdown", "Run the standalone Markdown consumer tests")
        .dependOn(&markdown_tests.step);
    all.dependOn(&markdown_tests.step);
    const locale = b.createModule(.{
        .root_source_file = b.path("app/autocode/i18n/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const project = b.createModule(.{
        .root_source_file = b.path("app/autocode/project/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zigui_base", .module = base }},
    });
    const toml = b.addModule("zigui_toml", .{
        .root_source_file = b.path("pkg/toml/src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const toml_tests = b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/toml/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zigui_toml", .module = toml }},
    }) }));
    b.step("test-toml", "Run the standalone TOML consumer tests").dependOn(&toml_tests.step);
    all.dependOn(&toml_tests.step);
    const syntax = @import("tools/build_syntax.zig").createModule(b, target, optimize);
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
        },
    });
    const shell = b.createModule(.{
        .root_source_file = b.path("app/autocode/shell/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zigui_ui", .module = ui },
            .{ .name = "autocode_i18n", .module = locale },
            .{ .name = "autocode_project", .module = project },
            .{ .name = "zigui_markdown", .module = markdown },
            .{ .name = "autocode_settings", .module = settings },
        },
    });
    const test_workbench = b.step(
        "test-workbench",
        "Run workspace, project, settings and extension tests",
    );
    for ([_]*std.Build.Module{ shell, project, settings, extensions, icons, syntax }) |module| {
        const tests = b.addRunArtifact(b.addTest(.{ .root_module = module }));
        test_workbench.dependOn(&tests.step);
        all.dependOn(&tests.step);
    }
    if (target.result.os.tag != .windows) return;
    const terminal_test = b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("app/autocode/platform/windows/terminal.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zigui_base", .module = base }},
    }) }));
    test_workbench.dependOn(&terminal_test.step);
    all.dependOn(&terminal_test.step);
    const host_test = b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("app/autocode/extension_host.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "autocode_extensions", .module = extensions },
            .{ .name = "autocode_settings", .module = settings },
            .{ .name = "autocode_shell", .module = shell },
            .{ .name = "autocode_i18n", .module = locale },
        },
    }) }));
    test_workbench.dependOn(&host_test.step);
    all.dependOn(&host_test.step);
    const lsp_test = b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("app/autocode/lsp/tests.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zigui_proc", .module = proc },
            .{ .name = "zigui_base", .module = base },
            .{ .name = "autocode_shell", .module = shell },
            .{ .name = "autocode_settings", .module = settings },
        },
    }) }));
    test_workbench.dependOn(&lsp_test.step);
    all.dependOn(&lsp_test.step);
    const exe = b.addExecutable(.{ .name = "autocode", .root_module = b.createModule(.{
        .root_source_file = b.path("app/autocode/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zigui_ui", .module = ui },
            .{ .name = "zigui_base", .module = base },
            .{ .name = "autocode_i18n", .module = locale },
            .{ .name = "autocode_project", .module = project },
            .{ .name = "autocode_shell", .module = shell },
            .{ .name = "autocode_settings", .module = settings },
            .{ .name = "autocode_extensions", .module = extensions },
            .{ .name = "zigui_markdown", .module = markdown },
            .{ .name = "zigui_proc", .module = proc },
        },
    }) });
    const location_test = b.addRunArtifact(b.addTest(.{ .root_module = exe.root_module }));
    test_workbench.dependOn(&location_test.step);
    exe.subsystem = .windows;
    b.installArtifact(exe);
    b.installDirectory(.{
        .source_dir = b.path("examples/extensions/catppuccin"),
        .install_dir = .bin,
        .install_subdir = "catalog/catppuccin",
        .include_extensions = &.{ "extension.toml", "LICENSE", ".json" },
    });
    b.installDirectory(.{
        .source_dir = b.path("examples/extensions/zig"),
        .install_dir = .bin,
        .install_subdir = "catalog/zig",
        .include_extensions = &.{ ".toml", ".scm", "LICENSE" },
    });
    b.installDirectory(.{
        .source_dir = b.path("examples/extensions/catppuccin-icons"),
        .install_dir = .bin,
        .install_subdir = "catalog/catppuccin-icons",
        .include_extensions = &.{ "extension.toml", "LICENSE", ".json", ".svg" },
    });
    b.installDirectory(.{
        .source_dir = b.path("examples/extensions/symbols"),
        .install_dir = .bin,
        .install_subdir = "defaults/symbols",
        .include_extensions = &.{ "extension.toml", "LICENSE", ".json", ".svg" },
    });
    b.installFile("third_party/tree-sitter/LICENSE", "licenses/tree-sitter.txt");
    b.installFile("third_party/tree-sitter-zig/LICENSE", "licenses/tree-sitter-zig.txt");
    b.installFile("third_party/pcre2/UPSTREAM-LICENSE", "licenses/pcre2.txt");
    for ([_][]const u8{ "NOTICE.txt", "UPSTREAM-LICENSES.txt" }) |name| {
        b.installFile(
            b.fmt("app/autocode/shell/activity_icons/{s}", .{name}),
            b.fmt("licenses/activity-icons/{s}", .{name}),
        );
    }
    const run = b.addRunArtifact(exe);
    run.setCwd(b.path("."));
    run.addPassthruArgs();
    b.step("workbench", "Open the Autocode workspace").dependOn(&run.step);

    const extension_cli = b.addExecutable(.{
        .name = "autocode-extensions",
        .root_module = b.createModule(.{
            .root_source_file = b.path("app/autocode/extension_cli.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "autocode_settings", .module = settings },
                .{ .name = "autocode_extensions", .module = extensions },
            },
        }),
    });
    extension_cli.subsystem = .console;
    b.installArtifact(extension_cli);
}

fn addSupportTests(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    base: *std.Build.Module,
    proc: *std.Build.Module,
    all: *std.Build.Step,
) void {
    const text = b.addModule("zigui_text", .{
        .root_source_file = b.path("pkg/text/src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const net = b.addModule("zigui_net", .{
        .root_source_file = b.path("pkg/net/src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zigui_base", .module = base }},
    });
    const net_tests = b.createModule(.{
        .root_source_file = b.path("tests/net/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zigui_base", .module = base },
            .{ .name = "zigui_net", .module = net },
        },
    });
    const proc_tests = b.createModule(.{
        .root_source_file = b.path("tests/proc/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zigui_proc", .module = proc }},
    });
    const sqlite_header: Translator = .init(b.dependency("translate_c", .{}), .{
        .c_source_file = b.path("third_party/sqlite/sqlite3.h"),
        .target = target,
        .optimize = optimize,
    });
    const sqlite = b.addLibrary(.{
        .name = "zigui_sqlite",
        .root_module = b.createModule(.{
            .target = target,
            .optimize = .ReleaseFast,
            .link_libc = true,
        }),
    });
    sqlite.root_module.addCSourceFile(.{
        .file = b.path("third_party/sqlite/sqlite3.c"),
        .flags = &.{
            "-DSQLITE_THREADSAFE=2",
            "-DSQLITE_DQS=0",
            "-DSQLITE_OMIT_LOAD_EXTENSION",
            "-DSQLITE_DEFAULT_WAL_SYNCHRONOUS=1",
        },
    });
    const db = b.addModule("zigui_db", .{
        .root_source_file = b.path("pkg/db/src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "sqlite_c", .module = sqlite_header.mod }},
    });
    db.linkLibrary(sqlite);
    const db_tests = b.createModule(.{
        .root_source_file = b.path("tests/db/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zigui_db", .module = db }},
    });
    if (target.result.os.tag == .windows) {
        const fake = b.addExecutable(.{ .name = "fake-agent", .root_module = b.createModule(.{
            .root_source_file = b.path("tests/proc/fake_agent.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zigui_proc", .module = proc }},
        }) });
        const options = b.addOptions();
        options.addOptionPath("fake_agent", fake.getEmittedBin());
        proc_tests.addOptions("proc_test_options", options);
    }
    const test_net = b.step("test-net", "Run HTTP and SSE tests");
    for ([_]*std.Build.Step{
        b.step("test-text", "Run text storage tests"),
        test_net,
        test_net,
        b.step("test-proc", "Run process and JSONL tests"),
        b.step("test-db", "Run SQLite tests"),
    }, [_]*std.Build.Module{ text, net, net_tests, proc_tests, db_tests }) |step, module| {
        const run = b.addRunArtifact(b.addTest(.{ .root_module = module }));
        step.dependOn(&run.step);
        all.dependOn(&run.step);
    }
}

const ToolDeps = struct {
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    ui: *std.Build.Module,
    base: *std.Build.Module,
    counter: *std.Build.Module,
    gallery: *std.Build.Module,
};

/// `zig build <name> -- args`: builds `tools/<name>.zig` and runs it from the build root.
fn addTool(
    b: *std.Build,
    comptime name: []const u8,
    desc: []const u8,
    d: ToolDeps,
) *std.Build.Step.Compile {
    const exe = b.addExecutable(.{ .name = name, .root_module = b.createModule(.{
        .root_source_file = b.path("tools/" ++ name ++ ".zig"),
        .target = d.target,
        .optimize = d.optimize,
        .imports = &.{
            .{ .name = "zigui_ui", .module = d.ui },
            .{ .name = "zigui_base", .module = d.base },
            .{ .name = "counter", .module = d.counter },
            .{ .name = "gallery", .module = d.gallery },
        },
    }) });
    const run = b.addRunArtifact(exe);
    run.setCwd(b.path("."));
    run.addPassthruArgs();
    b.step(name, desc).dependOn(&run.step);
    return exe;
}
