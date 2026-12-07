//! Scene 的零件写入、strict 校验、检查点、撤销和观测文字测试。

const std = @import("std");
const forma_mesh = @import("zigui_forma_mesh");
const Scene = @import("Scene.zig");
const Diagnostic = @import("Diagnostic.zig");

const testing = std.testing;
const Mesh = forma_mesh.Mesh;
const Vec3 = forma_mesh.Vec3;

/// 中心在原点、边长为 1 的盒子；`open` 时去掉顶面。
fn box(gpa: std.mem.Allocator, open: bool) !Mesh {
    var m: Mesh = .empty;
    errdefer m.deinit(gpa);
    for ([_]Vec3{
        .init(-0.5, -0.5, -0.5),
        .init(0.5, -0.5, -0.5),
        .init(0.5, 0.5, -0.5),
        .init(-0.5, 0.5, -0.5),
        .init(-0.5, -0.5, 0.5),
        .init(0.5, -0.5, 0.5),
        .init(0.5, 0.5, 0.5),
        .init(-0.5, 0.5, 0.5),
    }) |p| _ = try m.addVert(gpa, p);
    const faces = [_][4]u32{
        .{ 4, 5, 6, 7 }, .{ 0, 3, 2, 1 }, .{ 0, 1, 5, 4 },
        .{ 2, 3, 7, 6 }, .{ 3, 0, 4, 7 }, .{ 1, 2, 6, 5 },
    };
    for (faces[@intFromBool(open)..]) |f| _ = try m.addFace(gpa, &f, 1, null);
    return m;
}

fn textOf(gpa: std.mem.Allocator, scene: *const Scene) ![]u8 {
    var obs = try Scene.observe(gpa, scene, 0, null);
    defer obs.deinit(gpa);
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    obs.writeText(&out.writer) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

test "strict mode rejects an open mesh and leaves the scene unchanged" {
    const gpa = testing.allocator;
    var scene: Scene = .{ .strict_manifold = true };
    defer scene.deinit(gpa);
    var diag: Diagnostic = .empty;
    defer diag.deinit(gpa);
    var open = try box(gpa, true);
    defer open.deinit(gpa);
    try testing.expectError(error.InvariantViolation, scene.setPart(gpa, "lid", &open, &diag));
    try testing.expectEqualStrings("invariant violation on 'lid': non-manifold result " ++
        "(WT=false, CW=true, NM=0, B=4, NaN=0) (auto-rolled back)", diag.message);
    try testing.expectEqual(@as(usize, 0), scene.partList().len);
}

test "an inside-out closed mesh is flipped, the caller's copy is not" {
    const gpa = testing.allocator;
    var scene: Scene = .{ .strict_manifold = true };
    defer scene.deinit(gpa);
    var diag: Diagnostic = .empty;
    defer diag.deinit(gpa);
    var m = try box(gpa, false);
    defer m.deinit(gpa);
    m.flipWinding();
    try scene.setPart(gpa, "a", &m, &diag);
    var inv = try forma_mesh.Invariants.compute(gpa, scene.getPart("a").?);
    defer inv.deinit(gpa);
    try testing.expect(inv.signed_volume > 0);
    try testing.expectEqual(@as(u32, 6), m.faceCorners(0)[1]);
}

test "face budget, unknown part and nothing-to-undo report reference messages" {
    const gpa = testing.allocator;
    var scene: Scene = .{ .max_faces_per_part = 5 };
    defer scene.deinit(gpa);
    var diag: Diagnostic = .empty;
    defer diag.deinit(gpa);
    var m = try box(gpa, false);
    defer m.deinit(gpa);
    try testing.expectError(error.OpFailed, scene.setPart(gpa, "a", &m, &diag));
    try testing.expectEqualStrings(
        "operation failed: part 'a' has 6 faces, exceeding safety budget (5)",
        diag.message,
    );
    try testing.expectError(error.UnknownPart, scene.removePart(gpa, "x", &diag));
    try testing.expectEqualStrings("unknown part 'x' (existing parts: none)", diag.message);
    try testing.expectError(error.NothingToUndo, scene.undo(gpa, &diag));
}

test "checkpoint, rollback and undo share parts and restore by name order" {
    const gpa = testing.allocator;
    var scene: Scene = .empty;
    defer scene.deinit(gpa);
    var diag: Diagnostic = .empty;
    defer diag.deinit(gpa);
    var m = try box(gpa, false);
    defer m.deinit(gpa);
    try scene.setPart(gpa, "b", &m, &diag);
    try scene.setPart(gpa, "a", &m, &diag);
    try testing.expectEqualStrings("a", scene.partList()[0].name);

    const reply = try scene.tx(gpa, "checkpoint", "t", &diag);
    defer gpa.free(reply);
    try testing.expectEqualStrings("OK checkpoint 't' saved (parts=2)", reply);
    try testing.expectEqual(@as(u32, 2), scene.partList()[0].refs);

    try scene.removePart(gpa, "a", &diag);
    try testing.expectEqual(@as(usize, 1), scene.partList().len);
    const back = try scene.tx(gpa, "rollback", "t", &diag);
    defer gpa.free(back);
    const prefix = "OK rolled back to 't'\nOK [0.00ms] parts=2\n- a:";
    try testing.expect(std.mem.startsWith(u8, back, prefix));
    try scene.undo(gpa, &diag);
    try testing.expectEqual(@as(usize, 1), scene.partList().len);
    try testing.expectError(error.UnknownCheckpoint, scene.rollback(gpa, "nope", &diag));
    try testing.expectError(error.UnknownTxAction, scene.tx(gpa, "redo", "t", &diag));
    try testing.expectEqualStrings("unknown tx action 'redo'", diag.message);
}

test "observe reports changes against previous stats and warns about open parts" {
    const gpa = testing.allocator;
    var scene: Scene = .empty;
    defer scene.deinit(gpa);
    var diag: Diagnostic = .empty;
    defer diag.deinit(gpa);
    var m = try box(gpa, false);
    defer m.deinit(gpa);
    try scene.setPart(gpa, "keep", &m, &diag);
    try scene.setPart(gpa, "gone", &m, &diag);
    const prev = try Scene.stats(gpa, &scene);
    defer Scene.freeStats(gpa, prev);

    var open = try box(gpa, true);
    defer open.deinit(gpa);
    try scene.setPart(gpa, "keep", &open, &diag);
    try scene.removePart(gpa, "gone", &diag);
    var obs = try Scene.observe(gpa, &scene, 1.5, prev);
    defer obs.deinit(gpa);
    try testing.expect(!obs.ok);
    const diff = "diff: keep: vol -0.167 -> 0.833 | F -1; -gone";
    const warning = "WARN: part 'keep' invalid solid (WT=false";
    try testing.expect(std.mem.indexOf(u8, obs.body, diff) != null);
    try testing.expect(std.mem.indexOf(u8, obs.body, warning) != null);
}

fn cycle(gpa: std.mem.Allocator) !void {
    var scene: Scene = .{ .strict_manifold = true };
    defer scene.deinit(gpa);
    var diag: Diagnostic = .empty;
    defer diag.deinit(gpa);
    var m = try box(gpa, false);
    defer m.deinit(gpa);
    try scene.setPart(gpa, "a", &m, &diag);
    try scene.checkpoint(gpa, "t");
    try scene.pushUndo(gpa);
    try scene.setPart(gpa, "b", &m, &diag);
    try scene.rollback(gpa, "t", &diag);
    const text = try textOf(gpa, &scene);
    gpa.free(text);
    try scene.addWarning(gpa, "w");
    scene.clearMessages(gpa);
}

test "scene paths leak nothing on allocation failure" {
    try @import("alloc_check.zig").check(cycle);
}

test "export borrows latest or named part and merges after latest is deleted" {
    const gpa = testing.allocator;
    var scene: Scene = .{};
    defer scene.deinit(gpa);
    var diag: Diagnostic = .empty;
    defer diag.deinit(gpa);
    var shape = try box(gpa, false);
    defer shape.deinit(gpa);
    var merged: Mesh = .empty;
    defer merged.deinit(gpa);
    try scene.setPart(gpa, "c", &shape, &diag);
    shape.translate(.init(2, 0, 0));
    try scene.setPart(gpa, "b", &shape, &diag);
    try scene.setPart(gpa, "a", &shape, &diag);
    try scene.checkpoint(gpa, "latest");
    try testing.expectEqual(scene.getPart("a").?, try scene.exportMesh(gpa, null, &merged));
    try scene.removePart(gpa, "a", &diag);
    try testing.expectEqual(scene.getPart("b").?, try scene.exportMesh(gpa, "b", &merged));
    const result = try scene.exportMesh(gpa, null, &merged);
    try testing.expectEqual(@as(usize, 12), result.faces.items.len);
    try testing.expectApproxEqAbs(@as(f64, 3), result.aabb().size().x, 1e-12);
    try scene.rollback(gpa, "latest", &diag);
    try testing.expectEqual(scene.getPart("a").?, try scene.exportMesh(gpa, null, &merged));
}
