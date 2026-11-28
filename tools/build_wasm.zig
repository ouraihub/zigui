//! Build the standalone Wasm runtime, guest examples and regression tests.
const std = @import("std");

/// Registers native runtime tests and freestanding ABI fixtures.
pub fn addWasmTests(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    all: *std.Build.Step,
) void {
    const wasm = b.addModule("zigui_wasm", .{
        .root_source_file = b.path("pkg/wasm/src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const guest_target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .cpu_model = .{ .explicit = &std.Target.wasm.cpu.mvp },
        .os_tag = .freestanding,
    });
    const sdk = b.addModule("autocode_ext_sdk", .{
        .root_source_file = b.path("pkg/ext_sdk/src/root.zig"),
    });
    const guest = b.addExecutable(.{ .name = "wasm-test-guest", .root_module = b.createModule(.{
        .root_source_file = b.path("tests/wasm/guest.zig"),
        .target = guest_target,
        .optimize = .ReleaseSmall,
    }) });
    guest.entry = .disabled;
    guest.rdynamic = true;
    guest.stack_size = 64 * 1024;
    const consumer = b.createModule(.{
        .root_source_file = b.path("tests/wasm/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zigui_wasm", .module = wasm }},
    });
    consumer.addAnonymousImport("guest_wasm", .{ .root_source_file = guest.getEmittedBin() });
    const zls = b.addExecutable(.{ .name = "autocode-zls-example", .root_module = b.createModule(.{
        .root_source_file = b.path("examples/extensions/zls.zig"),
        .target = guest_target,
        .optimize = .ReleaseSmall,
        .imports = &.{.{ .name = "autocode_ext_sdk", .module = sdk }},
    }) });
    zls.entry = .disabled;
    zls.rdynamic = true;
    zls.stack_size = 64 * 1024;
    const host = b.createModule(.{
        .root_source_file = b.path("app/autocode/extensions/wasm_host.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zigui_wasm", .module = wasm },
            .{ .name = "autocode_ext_sdk", .module = sdk },
        },
    });
    host.addAnonymousImport("zls_wasm", .{ .root_source_file = zls.getEmittedBin() });
    host.addAnonymousImport("guest_wasm", .{ .root_source_file = guest.getEmittedBin() });
    const Fixture = enum { version, signature, offset, oversized, json, candidate };
    for (std.meta.tags(Fixture)) |kind| {
        const name = b.fmt("abi_{s}", .{@tagName(kind)});
        const options = b.addOptions();
        options.addOption(Fixture, "kind", kind);
        const fixture = b.addExecutable(.{ .name = name, .root_module = b.createModule(.{
            .root_source_file = b.path("tests/wasm/abi_guest.zig"),
            .target = guest_target,
            .optimize = .ReleaseSmall,
        }) });
        fixture.entry = .disabled;
        fixture.rdynamic = true;
        fixture.stack_size = 64 * 1024;
        fixture.root_module.addOptions("fixture_options", options);
        host.addAnonymousImport(name, .{ .root_source_file = fixture.getEmittedBin() });
    }
    const step = b.step("test-wasm", "Run interpreter and freestanding guest tests");
    for ([_]*std.Build.Module{ wasm, consumer, host }) |module| {
        const run = b.addRunArtifact(b.addTest(.{ .root_module = module }));
        step.dependOn(&run.step);
        all.dependOn(&run.step);
    }
    const spec_step = b.step("test-wasm-spec", "Run selected WebAssembly spec regression cases");
    if (b.option([]const u8, "wasm-spec", "Path to zwasm's wasm-2.0-assert corpus")) |path| {
        const options = b.addOptions();
        options.addOption([]const u8, "path", path);
        const spec = b.createModule(.{
            .root_source_file = b.path("tests/wasm/spec.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zigui_wasm", .module = wasm }},
        });
        spec.addOptions("spec_options", options);
        const run = b.addRunArtifact(b.addTest(.{ .root_module = spec }));
        run.setCwd(b.path("."));
        run.has_side_effects = true;
        spec_step.dependOn(&run.step);
    } else {
        spec_step.dependOn(&b.addFail("Pass -Dwasm-spec pointing to the corpus").step);
    }
}
