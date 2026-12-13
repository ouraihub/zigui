//! Build the pinned native syntax runtime, grammar, and 8-bit regex interpreter.
const std = @import("std");
const Translator = @import("translate_c").Translator;

pub fn createModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Module {
    const ts_include = b.path("third_party/tree-sitter/lib/include");
    const pcre_src = b.path("third_party/pcre2/src");
    const generated = b.addWriteFiles();
    _ = generated.addCopyFile(b.path("third_party/pcre2/src/config.h.generic"), "config.h");
    _ = generated.addCopyFile(b.path("third_party/pcre2/src/pcre2.h.generic"), "pcre2.h");
    const chartables = generated.addCopyFile(
        b.path("third_party/pcre2/src/pcre2_chartables.c.dist"),
        "pcre2_chartables.c",
    );
    const header = generated.add("syntax.h",
        \\#define PCRE2_STATIC
        \\#define PCRE2_CODE_UNIT_WIDTH 8
        \\#include "pcre2.h"
        \\#include <tree_sitter/api.h>
        \\const TSLanguage *tree_sitter_ini(void);
        \\const TSLanguage *tree_sitter_zig(void);
        \\const TSLanguage *tree_sitter_c(void);
        \\const TSLanguage *tree_sitter_cpp(void);
        \\const TSLanguage *tree_sitter_c_sharp(void);
        \\const TSLanguage *tree_sitter_python(void);
        \\const TSLanguage *tree_sitter_typescript(void);
        \\const TSLanguage *tree_sitter_tsx(void);
        \\const TSLanguage *tree_sitter_css(void);
        \\const TSLanguage *tree_sitter_svelte(void);
        \\const TSLanguage *tree_sitter_astro(void);
    );
    const c: Translator = .init(b.dependency("translate_c", .{}), .{
        .c_source_file = header,
        .target = target,
        .optimize = optimize,
    });
    c.addIncludePath(ts_include);

    const native = b.addLibrary(.{
        .name = "autocode_syntax_native",
        .linkage = .static,
        .root_module = b.createModule(.{
            .target = target,
            .optimize = .ReleaseFast,
            .link_libc = true,
        }),
    });
    native.root_module.addIncludePath(ts_include);
    native.root_module.addIncludePath(b.path("third_party/tree-sitter/lib/src"));
    native.root_module.addIncludePath(b.path("third_party/tree-sitter-zig/src"));
    native.root_module.addCSourceFile(.{
        .file = b.path("third_party/tree-sitter/lib/src/lib.c"),
        .flags = &.{"-std=gnu11"},
    });
    native.root_module.addCSourceFile(.{
        .file = b.path("third_party/tree-sitter-zig/src/parser.c"),
        .flags = &.{"-std=c11"},
    });
    // Its generated parser header is byte-identical to the copy in tree-sitter-zig.
    native.root_module.addCSourceFile(.{
        .file = b.path("third_party/tree-sitter-ini/src/parser.c"),
        .flags = &.{"-std=c11"},
    });
    native.root_module.addCSourceFile(.{
        .file = b.path("third_party/tree-sitter-c/src/parser.c"),
        .flags = &.{"-std=c11"},
    });
    for ([_][]const u8{
        "tree-sitter-cpp/src",                   "tree-sitter-c-sharp/src",        "tree-sitter-python/src",
        "tree-sitter-typescript/typescript/src", "tree-sitter-typescript/tsx/src", "tree-sitter-css/src",
        "tree-sitter-svelte/src",                "tree-sitter-astro/src",
    }) |root| native.root_module.addCSourceFiles(.{
        .root = b.path(b.fmt("third_party/{s}", .{root})),
        .files = &.{ "parser.c", "scanner.c" },
        .flags = &.{"-std=c11"},
    });
    native.root_module.addIncludePath(b.path("third_party/tree-sitter-typescript/typescript/src"));
    native.root_module.addIncludePath(pcre_src);
    native.root_module.addIncludePath(generated.getDirectory());
    native.root_module.addCSourceFile(.{ .file = chartables, .flags = pcre_flags });
    native.root_module.addCSourceFiles(.{
        .root = pcre_src,
        .flags = pcre_flags,
        .files = &.{
            "pcre2_auto_possess.c",
            "pcre2_chkdint.c",
            "pcre2_compile.c",
            "pcre2_compile_cgroup.c",
            "pcre2_compile_class.c",
            "pcre2_config.c",
            "pcre2_context.c",
            "pcre2_error.c",
            "pcre2_extuni.c",
            "pcre2_find_bracket.c",
            "pcre2_maketables.c",
            "pcre2_match.c",
            "pcre2_match_data.c",
            "pcre2_newline.c",
            "pcre2_ord2utf.c",
            "pcre2_pattern_info.c",
            "pcre2_script_run.c",
            "pcre2_string_utils.c",
            "pcre2_study.c",
            "pcre2_tables.c",
            "pcre2_ucd.c",
            "pcre2_valid_utf.c",
            "pcre2_xclass.c",
        },
    });
    const module = b.createModule(.{
        .root_source_file = b.path("app/autocode/syntax/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "syntax_c", .module = c.mod }},
    });
    module.linkLibrary(native);
    return module;
}

// Do not define SUPPORT_JIT or build/link the JIT/SLJIT sources.
const pcre_flags: []const []const u8 = &.{
    "-std=c11",
    "-DHAVE_CONFIG_H",
    "-DSUPPORT_PCRE2_8",
    "-DSUPPORT_UNICODE",
    "-DPCRE2_CODE_UNIT_WIDTH=8",
    "-DPCRE2_STATIC",
};
