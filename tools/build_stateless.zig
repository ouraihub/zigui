const std = @import("std");
const Build = std.Build;

pub fn addStateless(
    b: *Build,
    target: Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    base: *Build.Module,
    common: *Build.Step,
    check: *Build.Step,
    compile_fail: *Build.Step,
) void {
    const module = b.addModule("zigui_stateless", .{
        .root_source_file = b.path("pkg/stateless/src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const imports: []const Build.Module.Import = &.{
        .{ .name = "zigui_stateless", .module = module },
    };
    const verify = b.step("check-stateless", "Compile state machine consumers");
    check.dependOn(verify);
    const tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/stateless/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = imports,
    }) });
    verify.dependOn(&tests.step);
    const suite = b.step("test-stateless", "Run state machine consumer and invalid graph tests");
    suite.dependOn(&b.addRunArtifact(tests).step);
    common.dependOn(suite);
    const upstream = b.step("test-stateless-upstream", "Run ported Stateless 5.21.0 cases");
    const ports = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/stateless/upstream/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = imports,
    }) });
    verify.dependOn(&ports.step);
    upstream.dependOn(&b.addRunArtifact(ports).step);
    addParameterErrors(b, upstream, compile_fail);
    suite.dependOn(upstream);

    const handoff = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/stateless/host_tasks.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zigui_base", .module = base },
            .{ .name = "zigui_stateless", .module = module },
        },
    }) });
    const delivery = b.step("test-host-tasks", "Test background to owner-thread delivery");
    delivery.dependOn(&b.addRunArtifact(handoff).step);
    verify.dependOn(&handoff.step);
    common.dependOn(delivery);
    // Opt-in: normal package checks must not require a .NET SDK or a package feed.
    const parity = b.step("test-stateless-parity", "Compare traces with .NET Stateless 5.21.0");
    const consumer = b.addExecutable(.{
        .name = "stateless-parity",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/stateless/parity/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = imports,
        }),
    });
    verify.dependOn(&consumer.step);
    const reference = b.addSystemCommand(&.{ "dotnet", "build" });
    reference.addFileArg(b.path("tests/stateless/parity/Reference.csproj"));
    reference.addFileInput(b.path("tests/stateless/parity/Program.cs"));
    reference.addArg("--artifacts-path");
    _ = reference.addOutputDirectoryArg("artifacts");
    reference.addArg("--output");
    const output = reference.addOutputDirectoryArg("reference");
    const compare = b.addSystemCommand(&.{"dotnet"});
    compare.addFileArg(output.path(b, "Reference.dll"));
    compare.addArtifactArg(consumer);
    compare.has_side_effects = true;
    parity.dependOn(&compare.step);
    inline for (.{
        .{ "stateless_duplicate", "DuplicateRule" },
        .{ "stateless_unreachable", "UnreachableState" },
    }) |case| {
        const fail = b.addSystemCommand(&.{
            b.graph.zig_exe,
            "test",
            "--dep",
            "zigui_stateless",
            "-Mroot=tests/compile_fail/" ++ case[0] ++ ".zig",
            "-Mzigui_stateless=pkg/stateless/src/root.zig",
        });
        fail.setCwd(b.path("."));
        fail.expectExitCode(1);
        fail.expectStdErrMatch("stateless: " ++ case[1]);
        fail.has_side_effects = true;
        compile_fail.dependOn(&fail.step);
        suite.dependOn(&fail.step);
    }
    inline for (.{
        .{ "stateless-order", "examples/stateless/order.zig", "Run the order example" },
        .{ "stateless-traffic-light", "examples/stateless/traffic_light.zig", "Run lights" },
        .{ "bench-stateless", "tools/bench_stateless.zig", "Measure synchronous dispatch" },
    }) |spec| {
        const exe = b.addExecutable(.{
            .name = spec[0],
            .root_module = b.createModule(.{
                .root_source_file = b.path(spec[1]),
                .target = target,
                .optimize = optimize,
                .imports = imports,
            }),
        });
        verify.dependOn(&exe.step);
        b.step(spec[0], spec[2]).dependOn(&b.addRunArtifact(exe).step);
    }
}

fn addParameterErrors(b: *Build, suite: *Build.Step, negative: *Build.Step) void {
    const dir = "tests/stateless/upstream/metadata/compile_fail/";
    inline for (.{
        .{ "extra_int", "expected at most 2 tuple fields; found 3" },
        .{ "extra_string", "expected at most 2 tuple fields; found 3" },
        .{ "missing_mixed", "missing tuple field with index 1" },
        .{ "missing_string", "missing tuple field with index 1" },
        .{ "negative_index", "type 'usize' cannot represent integer value '-1'" },
        .{ "null_args", "expected type '[3]i32', found '@TypeOf(null)'" },
        .{ "past_end", "index 5 outside array of length 3" },
        .{ "wrong_string", "expected type '[]const u8', found 'comptime_int'" },
        .{ "wrong_type", "expected type 'u16', found 'i32'" },
    }) |case| {
        const fail = b.addSystemCommand(&.{
            b.graph.zig_exe,
            "test",
            "--dep",
            "zigui_stateless",
            "-Mroot=" ++ dir ++ case[0] ++ ".zig",
            "-Mzigui_stateless=pkg/stateless/src/root.zig",
        });
        fail.setCwd(b.path("."));
        fail.expectExitCode(1);
        fail.expectStdErrMatch(case[1]);
        fail.has_side_effects = true;
        suite.dependOn(&fail.step);
        negative.dependOn(&fail.step);
    }
}
