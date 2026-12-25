//! Compare deterministic consumer output with the pinned reference traces.
const std = @import("std");

pub fn addDataflow(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    dataflow: *std.Build.Module,
    check: *std.Build.Step,
    all: *std.Build.Step,
) void {
    const imports = &[_]std.Build.Module.Import{.{ .name = "zigui_dataflow", .module = dataflow }};
    const test_step = b.step("test-dataflow", "Test dataflow blocks and device pipelines");
    const verify = b.step("check-dataflow", "Compile Dataflow and its standalone consumers");
    check.dependOn(verify);
    all.dependOn(test_step);
    const tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/dataflow/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = imports,
    }) });
    verify.dependOn(&tests.step);
    test_step.dependOn(&b.addRunArtifact(tests).step);
    const soak = b.addExecutable(.{
        .name = "dataflow-soak",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/dataflow/soak/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = imports,
        }),
    });
    verify.dependOn(&soak.step);
    const run_soak = b.addRunArtifact(soak);
    run_soak.has_side_effects = true;
    run_soak.addPassthruArgs();
    const stability = b.step("test-dataflow-stability", "Verify bounded delivery and run the timed soak (pass -- seconds)");
    stability.dependOn(&run_soak.step);
    stability.dependOn(&b.addRunArtifact(tests).step);
    const upstream = b.step("test-dataflow-upstream", "Run ported .NET 8 Dataflow scenarios");
    const ports = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/dataflow/upstream/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = imports,
    }) });
    verify.dependOn(&ports.step);
    upstream.dependOn(&b.addRunArtifact(ports).step);
    test_step.dependOn(upstream);
    inline for (.{ "post", "send", "receive", "stream", "available", "observable", "encapsulate" }) |name| {
        const negative = b.addSystemCommand(&.{
            b.graph.zig_exe,                                                  "test",                                       "--dep", "zigui_dataflow",
            "-Mroot=tests/dataflow/upstream/compile_fail/" ++ name ++ ".zig", "-Mzigui_dataflow=pkg/dataflow/src/root.zig",
        });
        negative.setCwd(b.path("."));
        negative.expectExitCode(1);
        negative.expectStdErrMatch("found '@TypeOf(null)'");
        negative.has_side_effects = true;
        upstream.dependOn(&negative.step);
    }
    const example = b.addExecutable(.{
        .name = "dataflow-device",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/dataflow/device.zig"),
            .target = target,
            .optimize = optimize,
            .imports = imports,
        }),
    });
    verify.dependOn(&example.step);
    b.step("dataflow-device", "Run the sensor pipeline").dependOn(&b.addRunArtifact(example).step);
    const trace = b.addExecutable(.{
        .name = "dataflow-parity",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/dataflow/parity/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = imports,
        }),
    });
    verify.dependOn(&trace.step);
    const compare = b.addRunArtifact(trace);
    compare.expectStdOutEqual(@embedFile("../tests/dataflow/parity/expected.txt"));
    b.step("test-dataflow-parity", "Check the 24 Dataflow reference traces").dependOn(&compare.step);
    test_step.dependOn(&compare.step);
}
