//! Opt in to the local zig-kit engine without making it a dependency of standalone zigui.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const kit = b.dependency("zig_kit", .{
        .target = target,
        .optimize = optimize,
        .design = false,
    });
    const app = b.dependency("zigui", .{
        .target = target,
        .optimize = optimize,
        .@"external-diagram" = true,
    });
    const shell = app.module("autocode_shell");
    shell.addImport("autocode_diagram", kit.module("zig_kit_diagram"));

    const tests = b.step("test", "Run AutoCode Markdown tests with zig_kit_diagram");
    tests.dependOn(&app.builder.top_level_steps.get("test-autocode-mermaid").?.step);
    b.default_step = tests;
    if (target.result.os.tag == .windows) {
        b.step("check-autocode", "Compile the Windows workbench with the same shell")
            .dependOn(&app.artifact("autocode").step);
    }
}
