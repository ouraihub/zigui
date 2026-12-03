//! Register the forma 3D modeling packages under pkg/forma.
//! `zigui_forma_mesh` depends only on std; `zigui_forma_modeling` depends on mesh.
const std = @import("std");

pub fn addForma(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    all: *std.Build.Step,
) void {
    const mesh = b.addModule("zigui_forma_mesh", .{
        .root_source_file = b.path("pkg/forma/mesh/src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const modeling = b.addModule("zigui_forma_modeling", .{
        .root_source_file = b.path("pkg/forma/modeling/src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zigui_forma_mesh", .module = mesh }},
    });
    const scene = b.addModule("zigui_forma_scene", .{
        .root_source_file = b.path("pkg/forma/scene/src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zigui_forma_mesh", .module = mesh }},
    });
    const lang = b.addModule("zigui_forma_lang", .{
        .root_source_file = b.path("pkg/forma/lang/src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zigui_forma_mesh", .module = mesh },
            .{ .name = "zigui_forma_modeling", .module = modeling },
            .{ .name = "zigui_forma_scene", .module = scene },
        },
    });

    const test_forma = b.step("test-forma", "Run forma package tests");
    for ([_]struct { []const u8, *std.Build.Module }{
        .{ "test-forma-mesh", mesh },
        .{ "test-forma-modeling", modeling },
        .{ "test-forma-scene", scene },
        .{ "test-forma-lang", lang },
    }) |entry| {
        const run = b.addRunArtifact(b.addTest(.{ .root_module = entry[1] }));
        b.step(entry[0], "Run one forma package's tests").dependOn(&run.step);
        test_forma.dependOn(&run.step);
    }
    all.dependOn(test_forma);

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
    compare.setCwd(b.path("."));
    compare.has_side_effects = true;
    b.step("forma-compare", "Compare Forma geometry and script results with the reference engine")
        .dependOn(&compare.step);
}
