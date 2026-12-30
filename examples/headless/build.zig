const std = @import("std");

pub fn build(b: *std.Build) void {
    const options = .{ .target = b.standardTargetOptions(.{}), .optimize = b.standardOptimizeOption(.{}) };
    const zigui = b.dependency("zigui", options);
    const exe = b.addExecutable(.{
        .name = "headless",
        .root_module = b.createModule(.{
            .root_source_file = b.path("main.zig"),
            .target = options.target,
            .optimize = options.optimize,
            .imports = &.{.{ .name = "zigui_stateless", .module = zigui.module("zigui_stateless") }},
        }),
    });
    b.installArtifact(exe);
    const run = b.addRunArtifact(exe);
    const tests = b.step("test", "Check job notifications and scene layout without a window");
    tests.dependOn(&run.step);

    const note = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("note.zig"),
        .target = options.target,
        .optimize = options.optimize,
        .imports = &.{.{ .name = "zigui_note", .module = zigui.module("zigui_note") }},
    }) });
    const run_note = b.addRunArtifact(note);
    b.step("note", "Replay note transactions without a window or file system").dependOn(&run_note.step);
    tests.dependOn(&run_note.step);

    const chat = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("chat.zig"),
        .target = options.target,
        .optimize = options.optimize,
        .imports = &.{.{ .name = "zigui_ai", .module = zigui.module("zigui_ai") }},
    }) });
    const run_chat = b.addRunArtifact(chat);
    b.step("ai", "Run a Chat exchange against a local HTTP peer").dependOn(&run_chat.step);
    tests.dependOn(&run_chat.step);

    const agent = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("agent.zig"),
        .target = options.target,
        .optimize = options.optimize,
        .imports = &.{
            .{ .name = "zigui_agent", .module = zigui.module("zigui_agent") },
            .{ .name = "zigui_ai", .module = zigui.module("zigui_ai") },
        },
    }) });
    const run_agent = b.addRunArtifact(agent);
    b.step("agent", "Run a bounded tool loop without a window").dependOn(&run_agent.step);
    tests.dependOn(&run_agent.step);

    const provider = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("provider.zig"),
        .target = options.target,
        .optimize = options.optimize,
        .imports = &.{.{
            .name = "zigui_model_provider",
            .module = zigui.module("zigui_model_provider"),
        }},
    }) });
    const run_provider = b.addRunArtifact(provider);
    b.step("provider", "Check catalog edits without a window").dependOn(&run_provider.step);
    tests.dependOn(&run_provider.step);

    const protection = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("protection.zig"),
        .target = options.target,
        .optimize = options.optimize,
        .imports = &.{
            .{ .name = "zigui_base", .module = zigui.module("zigui_base") },
            .{ .name = "zigui_secrets", .module = zigui.module("zigui_secrets") },
        },
    }) });
    b.step("protection", "Check isolated lock and credential ownership")
        .dependOn(&b.addRunArtifact(protection).step);

    const scene = b.createModule(.{
        .root_source_file = b.path("scene.zig"),
        .target = options.target,
        .optimize = options.optimize,
        .imports = &.{
            .{ .name = "zigui_diagram", .module = zigui.module("zigui_diagram") },
            .{ .name = "zigui_math", .module = zigui.module("zigui_math") },
        },
    });
    const scene_exe = b.addExecutable(.{ .name = "scene", .root_module = scene });
    b.step("scene", "Lay out a flowchart with an embedded formula").dependOn(&b.addRunArtifact(scene_exe).step);
    tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = scene })).step);

    inline for (.{
        .{ "diagram", "flowchart.zig", "zigui_diagram" },
        .{ "math", "formula.zig", "zigui_math" },
    }) |example| {
        const sample = b.addExecutable(.{
            .name = example[0],
            .root_module = b.createModule(.{
                .root_source_file = b.path(example[1]),
                .target = options.target,
                .optimize = options.optimize,
                .imports = &.{.{ .name = example[2], .module = zigui.module(example[2]) }},
            }),
        });
        b.step(example[0], "Check geometry without a renderer").dependOn(&b.addRunArtifact(sample).step);
    }
}
