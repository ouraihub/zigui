//! Register support-package tests and their build-time fixtures.
const std = @import("std");
const Translator = @import("translate_c").Translator;

pub fn addSupportTests(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    base: *std.Build.Module,
    proc: *std.Build.Module,
    net: *std.Build.Module,
    package_install: *std.Build.Module,
    markdown: *std.Build.Module,
    toml: *std.Build.Module,
    all: *std.Build.Step,
) void {
    const install_tests = b.addRunArtifact(b.addTest(.{ .root_module = package_install }));
    b.step("test-package-install", "Test package installation and removal").dependOn(&install_tests.step);
    all.dependOn(&install_tests.step);
    const markdown_tests = b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/markdown/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zigui_markdown", .module = markdown }},
    }) }));
    b.step("test-markdown", "Run the standalone Markdown consumer tests")
        .dependOn(&markdown_tests.step);
    all.dependOn(&markdown_tests.step);
    const toml_tests = b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/toml/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zigui_toml", .module = toml }},
    }) }));
    b.step("test-toml", "Run the standalone TOML consumer tests").dependOn(&toml_tests.step);
    all.dependOn(&toml_tests.step);

    const text = b.addModule("zigui_text", .{
        .root_source_file = b.path("pkg/text/src/root.zig"),
        .target = target,
        .optimize = optimize,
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
