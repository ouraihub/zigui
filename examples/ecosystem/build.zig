const std = @import("std");

pub fn build(b: *std.Build) void {
    const options = .{ .target = b.standardTargetOptions(.{}), .optimize = b.standardOptimizeOption(.{}) };
    const ui = b.dependency("zigui", options).module("zigui_ui");
    const portico = b.dependency("portico", options).module("portico");
    const app = b.createModule(.{
        .root_source_file = b.path("src/app.zig"),
        .target = options.target,
        .optimize = options.optimize,
        .imports = &.{
            .{ .name = "zigui_ui", .module = ui },
            .{ .name = "portico", .module = portico },
        },
    });
    const exe = b.addExecutable(.{ .name = "ecosystem", .root_module = app });
    b.installArtifact(exe);
    const run = b.addRunArtifact(exe);
    b.step("run", "Open the shared seat counter").dependOn(&run.step);

    const tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/main.zig"),
        .target = options.target,
        .optimize = options.optimize,
        .imports = &.{
            .{ .name = "app", .module = app },
            .{ .name = "zigui_ui", .module = ui },
            .{ .name = "portico", .module = portico },
        },
    }) });
    b.step("test", "Check UI, HTTP, shutdown and failure").dependOn(&b.addRunArtifact(tests).step);
}
