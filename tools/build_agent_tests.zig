//! The protocol peer is available only to the isolated agent tests.
const Build = @import("std").Build;

pub fn add(
    b: *Build,
    target: Build.ResolvedTarget,
    optimize: @import("std").builtin.OptimizeMode,
    imports: []const Build.Module.Import,
    proc: *Build.Module,
    workbench: *Build.Step,
    common: *Build.Step,
    check: *Build.Step,
) void {
    const peer = b.addExecutable(.{ .name = "backend-peer", .root_module = b.createModule(.{
        .root_source_file = b.path("tests/proc/backend_peer.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zigui_proc", .module = proc }},
    }) });
    const root = b.createModule(.{
        .root_source_file = b.path("app/autocode/agents/peer_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = imports,
    });
    const options = b.addOptions();
    options.addOptionPath("peer", peer.getEmittedBin());
    root.addOptions("agent_test_options", options);
    const tests = b.addTest(.{ .root_module = root });
    const run = b.addRunArtifact(tests);
    b.step("test-agent-backends", "Exercise Pi, OMP and DSH over Windows pipes").dependOn(&run.step);
    workbench.dependOn(&run.step);
    common.dependOn(&run.step);
    check.dependOn(&tests.step);
}
