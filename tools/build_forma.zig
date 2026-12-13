//! Register the forma 3D modeling packages under pkg/forma.
//! `zigui_forma_mesh` depends only on std; `zigui_forma_modeling` depends on mesh.
const std = @import("std");

pub fn addForma(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    all: *std.Build.Step,
    check: *std.Build.Step,
    release: ?*std.Build.Step,
) void {
    const modules = createModules(b, target, optimize);
    const mesh = modules.mesh;
    const modeling = modules.modeling;
    const scene = modules.scene;
    const lang = modules.lang;
    const formats = modules.formats;
    const render = modules.render;

    const test_forma = b.step("test-forma", "Run forma package tests");
    for ([_]struct { []const u8, *std.Build.Module }{
        .{ "test-forma-mesh", mesh },
        .{ "test-forma-modeling", modeling },
        .{ "test-forma-scene", scene },
        .{ "test-forma-lang", lang },
        .{ "test-forma-formats", formats },
        .{ "test-forma-render", render },
    }) |entry| {
        const unit = b.addTest(.{ .root_module = entry[1] });
        check.dependOn(&unit.step);
        const run = b.addRunArtifact(unit);
        b.step(entry[0], "Run one forma package's tests").dependOn(&run.step);
        test_forma.dependOn(&run.step);
    }
    all.dependOn(test_forma);

    const cli = b.addExecutable(.{
        .name = "forma",
        .root_module = b.createModule(.{
            .root_source_file = b.path("pkg/forma/tools/forma.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zigui_forma_lang", .module = lang },
                .{ .name = "zigui_forma_scene", .module = scene },
                .{ .name = "zigui_forma_formats", .module = formats },
                .{ .name = "zigui_forma_render", .module = render },
                .{ .name = "zigui_forma_mesh", .module = mesh },
            },
        }),
    });
    const run_cli = b.addRunArtifact(cli);
    run_cli.addPassthruArgs();
    b.step("forma", "Run the Forma-Pipe export command").dependOn(&run_cli.step);
    const install_cli = b.addInstallArtifact(cli, .{});
    b.step("install-forma", "Install the standalone Forma tool").dependOn(&install_cli.step);

    const server_module = b.createModule(.{
        .root_source_file = b.path("pkg/forma/tools/forma_server.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zigui_forma_lang", .module = lang },
            .{ .name = "zigui_forma_scene", .module = scene },
            .{ .name = "zigui_forma_mesh", .module = mesh },
            .{ .name = "zigui_forma_modeling", .module = modeling },
            .{ .name = "zigui_forma_formats", .module = formats },
            .{ .name = "zigui_forma_render", .module = render },
        },
    });
    const server = b.addExecutable(.{ .name = "forma-server", .root_module = server_module });
    const run_server = b.addRunArtifact(server);
    run_server.addPassthruArgs();
    b.step("forma-server", "Run the Forma HTTP server").dependOn(&run_server.step);
    b.step("install-forma-server", "Install the Forma HTTP server").dependOn(&b.addInstallArtifact(server, .{}).step);
    const server_unit = b.addTest(.{ .root_module = server_module });
    check.dependOn(&server.step);
    check.dependOn(&server_unit.step);
    const test_server = b.addRunArtifact(server_unit);
    b.step("test-forma-server", "Test the Forma HTTP endpoints").dependOn(&test_server.step);

    const wasm_target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding });
    const wasm = createModules(b, wasm_target, .ReleaseSafe);
    const guest = b.addExecutable(.{ .name = "forma-wasm", .root_module = b.createModule(.{
        .root_source_file = b.path("pkg/forma/tools/forma_wasm.zig"),
        .target = wasm_target,
        .optimize = .ReleaseSafe,
        .single_threaded = true,
        .imports = &.{
            .{ .name = "zigui_forma_lang", .module = wasm.lang },
            .{ .name = "zigui_forma_scene", .module = wasm.scene },
            .{ .name = "zigui_forma_formats", .module = wasm.formats },
            .{ .name = "zigui_forma_render", .module = wasm.render },
            .{ .name = "zigui_forma_mesh", .module = wasm.mesh },
        },
    }) });
    guest.entry = .disabled;
    guest.rdynamic = true;
    guest.export_memory = true;
    guest.stack_size = 2 << 20;
    guest.max_memory = 2 << 30;
    const install_wasm = b.addInstallArtifact(guest, .{});
    const install_wasm_step = b.step("install-forma-wasm", "Install the freestanding Forma module and Node.js adapter");
    install_wasm_step.dependOn(&install_wasm.step);
    install_wasm_step.dependOn(&b.addInstallFileWithDir(b.path("pkg/forma/tools/forma.mjs"), .bin, "forma.mjs").step);

    const invariants = b.addExecutable(.{
        .name = "forma-invariants",
        .root_module = b.createModule(.{
            .root_source_file = b.path("pkg/forma/tools/forma_invariants.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zigui_forma_mesh", .module = mesh },
                .{ .name = "zigui_forma_modeling", .module = modeling },
            },
        }),
    });
    const cases = b.addExecutable(.{
        .name = "forma-cases",
        .root_module = b.createModule(.{
            .root_source_file = b.path("pkg/forma/tools/forma_cases.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zigui_forma_lang", .module = lang },
                .{ .name = "zigui_forma_scene", .module = scene },
            },
        }),
    });
    const run_cases = b.addRunArtifact(cases);
    run_cases.addPassthruArgs();
    b.step("forma-cases", "Run Forma-Pipe script cases").dependOn(&run_cases.step);

    // Needs Node.js and a reference forma checkout, so it is not part of `test`.
    const forma_ref = b.option(
        []const u8,
        "forma-ref",
        "Reference forma repository used by forma-compare (default ../../forma)",
    ) orelse "../../forma";
    const compare = b.addSystemCommand(&.{"node"});
    compare.addFileArg(b.path("pkg/forma/tests/compare.mjs"));
    compare.addArtifactArg(invariants);
    compare.addFileArg(b.path("pkg/forma/tests/cases.json"));
    compare.addArtifactArg(cases);
    compare.addFileArg(b.path("pkg/forma/tests/script_cases.json"));
    compare.addArg(forma_ref);
    const native_smoke = b.addSystemCommand(&.{"node"});
    native_smoke.addFileArg(b.path("pkg/forma/tests/native_smoke.mjs"));
    native_smoke.addArtifactArg(cli);
    b.step("test-forma-native", "Exercise Forma CLI and MCP model exports").dependOn(&native_smoke.step);
    const wasm_smoke = b.addSystemCommand(&.{"node"});
    wasm_smoke.addFileArg(b.path("pkg/forma/tests/wasm_smoke.mjs"));
    wasm_smoke.addArtifactArg(guest);
    wasm_smoke.addFileInput(b.path("pkg/forma/tools/forma.mjs"));
    wasm_smoke.setCwd(b.path("."));
    b.step("test-forma-wasm", "Exercise the Forma WASM session ABI with Node.js").dependOn(&wasm_smoke.step);
    if (release) |gate| {
        gate.dependOn(&test_server.step);
        gate.dependOn(&native_smoke.step);
        gate.dependOn(&wasm_smoke.step);
    }
    compare.setCwd(b.path("."));
    compare.has_side_effects = true;
    b.step("forma-compare", "Compare Forma geometry and script results with the reference engine")
        .dependOn(&compare.step);
}

const Modules = struct {
    mesh: *std.Build.Module,
    modeling: *std.Build.Module,
    scene: *std.Build.Module,
    lang: *std.Build.Module,
    formats: *std.Build.Module,
    render: *std.Build.Module,
};

fn createModules(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) Modules {
    const mesh = b.createModule(.{
        .root_source_file = b.path("pkg/forma/mesh/src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const modeling = b.createModule(.{
        .root_source_file = b.path("pkg/forma/modeling/src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zigui_forma_mesh", .module = mesh }},
    });
    const scene = b.createModule(.{
        .root_source_file = b.path("pkg/forma/scene/src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zigui_forma_mesh", .module = mesh }},
    });
    const lang = b.createModule(.{
        .root_source_file = b.path("pkg/forma/lang/src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zigui_forma_mesh", .module = mesh },
            .{ .name = "zigui_forma_modeling", .module = modeling },
            .{ .name = "zigui_forma_scene", .module = scene },
        },
    });
    const formats = b.createModule(.{
        .root_source_file = b.path("pkg/forma/formats/src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zigui_forma_mesh", .module = mesh }},
    });
    const render = b.createModule(.{
        .root_source_file = b.path("pkg/forma/render/src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zigui_forma_mesh", .module = mesh }},
    });
    return .{ .mesh = mesh, .modeling = modeling, .scene = scene, .lang = lang, .formats = formats, .render = render };
}
