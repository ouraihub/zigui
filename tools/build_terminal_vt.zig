//! Build the vendored terminal emulator and its C ABI bridge.
const std = @import("std");
const Translator = @import("translate_c").Translator;

pub fn createModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Module {
    const include = b.path("third_party/libvterm/include");
    const c: Translator = .init(b.dependency("translate_c", .{}), .{
        .name = "vterm_c",
        .c_source_file = b.path("third_party/libvterm/bridge.h"),
        .target = target,
        .optimize = optimize,
    });
    c.addIncludePath(include);

    const native = b.addLibrary(.{
        .name = "autocode_vterm",
        .linkage = .static,
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    native.root_module.addIncludePath(include);
    native.root_module.addCSourceFiles(.{
        .root = b.path("third_party/libvterm"),
        .flags = &.{"-std=c99"},
        .files = &.{
            "bridge.c",
            "src/encoding.c",
            "src/keyboard.c",
            "src/mouse.c",
            "src/parser.c",
            "src/pen.c",
            "src/screen.c",
            "src/state.c",
            "src/unicode.c",
            "src/vterm.c",
        },
    });
    c.mod.linkLibrary(native);
    return c.mod;
}
