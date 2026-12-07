//! zigui_forma_lang：Forma-Pipe 建模语言。在 `zigui_forma_scene` 的场景上执行脚本，出错时整段回滚。
//! 依赖 mesh、modeling、scene。尚未移植的函数和操作报 `error.Unsupported`。

const std = @import("std");
const forma_scene = @import("zigui_forma_scene");
const lexer = @import("lexer.zig");
const value = @import("value.zig");
const Evaluator = @import("Evaluator.zig");
const compact = @import("compact.zig");

const Allocator = std.mem.Allocator;
const Scene = forma_scene.Scene;
const Diagnostic = forma_scene.Diagnostic;

pub const Error = value.Error;
pub const Loader = value.Loader;
pub const spec = @import("spec.zig").get;
pub const Dialect = enum {
    pipe,
    compact,

    pub fn parse(name: []const u8) ?Dialect {
        for ([_][]const u8{ "pipe", "pipeline", "forma-pipe", "a", "default" }) |alias|
            if (std.ascii.eqlIgnoreCase(name, alias)) return .pipe;
        for ([_][]const u8{ "compact", "dsl", "forma-dsl", "b" }) |alias|
            if (std.ascii.eqlIgnoreCase(name, alias)) return .compact;
        return null;
    }
};

/// 在 `scene` 上执行 `src`。出错时场景回到执行前，说明写入 `diag`。
/// 成功时提交；失败不改变零件、检查点、撤销历史或上一次的观测消息。
pub fn run(gpa: Allocator, scene: *Scene, src: []const u8, diag: *Diagnostic) Error!void {
    var staged = try stage(gpa, scene, src, diag, .pipe, null);
    std.mem.swap(Scene, scene, &staged);
    staged.deinit(gpa);
}

fn stage(gpa: Allocator, scene: *const Scene, src: []const u8, diag: *Diagnostic, dialect: Dialect, loader: ?Loader) Error!Scene {
    var staged = try scene.forkForScript(gpa);
    errdefer staged.deinit(gpa);
    try staged.pushUndo(gpa);
    if (!std.unicode.utf8ValidateSlice(src)) {
        try diag.set(gpa, "script is not valid UTF-8", .{});
        return error.Syntax;
    }
    switch (dialect) {
        .pipe => try exec(gpa, &staged, src, diag, loader),
        .compact => try compact.exec(gpa, &staged, src, diag),
    }
    return staged;
}

fn exec(gpa: Allocator, scene: *Scene, src: []const u8, diag: *Diagnostic, loader: ?Loader) Error!void {
    const toks = try lexer.tokenize(gpa, src, diag);
    defer gpa.free(toks);
    var ev: Evaluator = .{ .gpa = gpa, .scene = scene, .diag = diag, .toks = toks, .loader = loader };
    defer ev.deinit();
    try ev.run();
}

/// 执行脚本并观测结果，与参照引擎的 `eval` 相同：观测里带相对执行前的变化。
/// 耗时记为 0，调用方可改写 `Observation.elapsed_ms`。结果归调用方所有。
pub fn eval(
    gpa: Allocator,
    scene: *Scene,
    src: []const u8,
    diag: *Diagnostic,
) Error!Scene.Observation {
    return evalWithLoader(gpa, scene, src, diag, null);
}

/// Same transaction semantics as eval; external assets are explicitly supplied by the host.
pub fn evalWithLoader(
    gpa: Allocator,
    scene: *Scene,
    src: []const u8,
    diag: *Diagnostic,
    loader: ?Loader,
) Error!Scene.Observation {
    return evalDialect(gpa, scene, src, diag, .pipe, loader);
}

pub fn evalDialect(
    gpa: Allocator,
    scene: *Scene,
    src: []const u8,
    diag: *Diagnostic,
    dialect: Dialect,
    loader: ?Loader,
) Error!Scene.Observation {
    const prev = try Scene.stats(gpa, scene);
    defer Scene.freeStats(gpa, prev);
    var staged = try stage(gpa, scene, src, diag, dialect, loader);
    defer staged.deinit(gpa);
    const observation = try Scene.observe(gpa, &staged, 0, prev);
    std.mem.swap(Scene, scene, &staged);
    return observation;
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("lang_test.zig");
    _ = @import("solid_ops_test.zig");
    _ = compact;
    _ = @import("face_feature_calls.zig");
    _ = @import("profile_calls.zig");
    _ = @import("mesh_transform_calls.zig");
    _ = @import("surface_feature_calls.zig");
}
