//! zigui: one build for every package. Each package is a module that imports only the modules
//! declared here. See wiki/active/zigui/architecture.md §2 for the dependency rules.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const release = @import("tools/build_release.zig").init(b);

    const base = b.addModule("zigui_base", .{
        .root_source_file = b.path("pkg/base/src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const dataflow = b.addModule("zigui_dataflow", .{
        .root_source_file = b.path("pkg/dataflow/src/root.zig"),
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
    const regen_shaders = b.step("regen-d3d11-shaders", "Regenerate embedded Shader Model 5.0 bytecode (Windows host)");
    if (b.graph.host.result.os.tag == .windows) {
        const compiler = b.addExecutable(.{ .name = "compile-d3d11-shaders", .root_module = b.createModule(.{
            .root_source_file = b.path("tools/compile_d3d11_shaders.zig"),
            .target = b.graph.host,
        }) });
        const compile = b.addRunArtifact(compiler);
        const source_dir = "pkg/ui/src/platform/windows/render/";
        compile.addFileArg2(b.path(source_dir ++ "d3d11.hlsl"), .{});
        const out = compile.addOutputDirectoryArg2("d3d11-shaders", .{});
        const update = b.addUpdateSourceFiles();
        inline for ([_][]const u8{ "vertex.dxbc", "pixel.dxbc", "pixel_subpixel.dxbc", "source.sha256" }) |name| {
            update.addCopyFileToSource(out.path(b, name), source_dir ++ "d3d11_shaders/" ++ name);
        }
        regen_shaders.dependOn(&update.step);
    } else {
        regen_shaders.dependOn(&b.addFail("Regenerating DXBC requires a Windows build host").step);
    }
    const model_services_view = b.addModule("zigui_model_services_view", .{
        .root_source_file = b.path("pkg/components/model_services_view/src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zigui_ui", .module = ui }},
    });
    const model_view_tests = b.addRunArtifact(b.addTest(.{ .root_module = model_services_view }));
    const model_view_consumer = b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/model_services_view/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "zigui_ui", .module = ui }, .{ .name = "zigui_model_services_view", .module = model_services_view } },
    }) }));
    const test_model_view = b.step("test-model-services-view", "Test model service components and the standalone page consumer");
    test_model_view.dependOn(&model_view_tests.step);
    test_model_view.dependOn(&model_view_consumer.step);
    const svg_tests = b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/svg/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zigui_svg", .module = svg }},
    }) }));
    svg_tests.setCwd(b.path("."));
    svg_tests.has_side_effects = true; // Read the current shipped assets on every run.
    const reference = b.step("test-svg-reference", "Render an external Rust file icon directory");
    const directory = b.option([]const u8, "svg-reference", "Path to Rust assets/icons/file_icons");
    if (directory != null and directory.?.len != 0) {
        const options = b.addOptions();
        options.addOption([]const u8, "directory", directory.?);
        const module = b.createModule(.{
            .root_source_file = b.path("tests/svg/reference.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zigui_svg", .module = svg }},
        });
        module.addOptions("reference_options", options);
        const run = b.addRunArtifact(b.addTest(.{ .root_module = module }));
        run.setCwd(b.path("."));
        run.has_side_effects = true;
        reference.dependOn(&run.step);
    } else reference.dependOn(&b.addFail("Pass -Dsvg-reference=<file_icons directory>").step);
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

    const suites = @import("tools/build_test_policy.zig").Suites.init(b, target, snapshot_update);
    const test_step = suites.common;
    const version_tests = b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tools/build_release.zig"),
        .target = b.graph.host,
    }) }));
    b.step("test-release-version", "Check Windows release version bounds")
        .dependOn(&version_tests.step);
    test_step.dependOn(&version_tests.step);
    const check = b.step("check", "Check source layout and compile without running product tests");
    const layout = b.addRunArtifact(b.addExecutable(.{
        .name = "check-layout",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/check_layout.zig"),
            .target = b.graph.host,
        }),
    }));
    layout.setCwd(b.path("."));
    layout.has_side_effects = true; // New files are not necessarily in the build graph yet.
    b.step("check-layout", "Check Zig file lengths and source placement").dependOn(&layout.step);
    check.dependOn(&layout.step);
    if (suites.release) |gate| gate.dependOn(check);
    test_step.dependOn(&layout.step);
    test_step.dependOn(test_model_view);
    const test_base = b.step("test-base", "Run the base package's tests");
    @import("tools/build_dataflow.zig").addDataflow(b, target, optimize, dataflow, check, test_step);
    const test_ui = b.step("test-ui", "Run the ui package's tests");

    const base_tests = b.addTest(.{ .root_module = base });
    check.dependOn(&base_tests.step);
    const base_unit = b.addRunArtifact(base_tests);
    test_base.dependOn(&base_unit.step);

    // B01: a log field that may carry user data must not compile.
    const compile_fail = b.step("test-compile-fail", "Check invalid consumer programs");
    @import("tools/build_stateless.zig").addStateless(
        b,
        target,
        optimize,
        base,
        test_step,
        check,
        compile_fail,
    );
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
    cf.expectStdErrMatch("log field 'wrapped'");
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
    const package_install = b.addModule("zigui_package_install", .{
        .root_source_file = b.path("pkg/package_install/src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zigui_proc", .module = proc }},
    });
    const package_install_view = b.addModule("zigui_package_install_view", .{
        .root_source_file = b.path("pkg/components/package_install_view/src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zigui_ui", .module = ui }},
    });
    const net = b.addModule("zigui_net", .{
        .root_source_file = b.path("pkg/net/src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zigui_base", .module = base }},
    });
    const markdown = b.addModule("zigui_markdown", .{
        .root_source_file = b.path("pkg/markdown/src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const toml = b.addModule("zigui_toml", .{
        .root_source_file = b.path("pkg/toml/src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    @import("tools/build_support.zig").addSupportTests(
        b,
        target,
        optimize,
        base,
        proc,
        net,
        package_install,
        markdown,
        toml,
        suites,
    );
    @import("tools/build_autocode.zig").addWorkbench(
        b,
        release,
        target,
        optimize,
        ui,
        base,
        svg,
        proc,
        net,
        model_services_view,
        package_install,
        package_install_view,
        markdown,
        toml,
        suites,
        check,
    );
    @import("tools/build_forma.zig").addForma(b, target, optimize, test_step, check, suites.release);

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
        demo.root_module.addWin32ResourceFile(.{ .file = release.resource });
        demo.root_module.addImport("autocode_runtime_dirs", b.createModule(.{
            .root_source_file = b.path("app/autocode/startup/runtime_dirs.zig"),
            .target = target,
            .optimize = optimize,
        }));
        const install_demo = b.addInstallArtifact(demo, .{
            .dest_sub_path = "demos/zigui-demo.exe",
            .pdb_dir = .disabled,
        });
        b.getInstallStep().dependOn(&install_demo.step);
    }
    const ui_tests = b.addTest(.{ .root_module = ui });
    check.dependOn(&ui_tests.step);
    const ui_unit = b.addRunArtifact(ui_tests);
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
        const native = suites.environment(b.createModule(.{
            .root_source_file = b.path("tests/windows/root.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zigui_ui", .module = ui },
                .{ .name = "zigui_base", .module = base },
                .{ .name = "test_options", .module = test_options.createModule() },
            },
        }), .native);
        test_native.dependOn(&native.step);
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
