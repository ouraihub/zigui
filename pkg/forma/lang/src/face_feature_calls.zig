//! Forma-Pipe arguments for extrusion, inset, and subdivision.
const std = @import("std");
const fm = @import("zigui_forma_mesh");
const features = @import("zigui_forma_modeling").face_features;
const value = @import("value.zig");
const Mesh = fm.Mesh;
const Args = value.Args;
const Ctx = value.Ctx;

const Op = enum { extrude, inset, subdiv };
const names = std.StaticStringMap(Op).initComptime(.{
    .{ "extrude", .extrude }, .{ "inset", .inset },
    .{ "subsurf", .subdiv },  .{ "subdiv", .subdiv },
});

/// Return false for operations outside this family. Replace the mesh only on success.
pub fn apply(mesh: *Mesh, name: []const u8, args: *const Args, ctx: Ctx, op_id: u32) value.Error!bool {
    const op = names.get(name) orelse return false;
    const result = switch (op) {
        .extrude => features.extrude(
            ctx.gpa,
            mesh,
            try selector(args, ctx),
            try args.num(ctx, 1, &.{ "dist", "d" }, null),
            null,
            op_id,
        ),
        .inset => features.inset(
            ctx.gpa,
            mesh,
            try selector(args, ctx),
            try args.num(ctx, 1, &.{ "amt", "amount" }, null),
            try args.num(ctx, 2, &.{"depth"}, 0),
            op_id,
        ),
        .subdiv => blk: {
            const levels = value.toCount(try args.num(ctx, 0, &.{ "levels", "level", "n" }, 1));
            if (levels == 0) return true;
            const crease: ?f64 = if (args.kwarg("crease") orelse args.posAt(1)) |arg| switch (arg.*) {
                .boolean => |enabled| if (enabled) 55 else null,
                .num => |deg| if (deg > 0) deg else null,
                else => null,
            } else null;
            break :blk features.subdiv(ctx.gpa, mesh, levels, crease, op_id);
        },
    } catch |err| return switch (err) {
        error.NoSelectedFaces => ctx.fail(error.OpFailed, "face selector matched 0 faces", .{}),
        error.ZeroExtrusionNormal => ctx.fail(error.OpFailed, "selected faces have zero average normal", .{}),
        error.InvalidValue => ctx.fail(error.InvalidValue, "non-finite geometry or argument", .{}),
        error.OutOfMemory => error.OutOfMemory,
        inline else => |mesh_err| ctx.fail(mesh_err, "{s}", .{@errorName(mesh_err)}),
    };
    mesh.deinit(ctx.gpa);
    mesh.* = result;
    return true;
}

fn selector(args: *const Args, ctx: Ctx) value.Error!features.Selector {
    const arg = args.kwarg("faces") orelse args.posAt(0) orelse
        return ctx.fail(error.Argument, "missing faces selector", .{});
    const text = try ctx.str(arg);
    return features.Selector.parse(text) catch
        return ctx.fail(error.InvalidValue, "invalid face selector '{s}'", .{text});
}

const scene_mod = @import("zigui_forma_scene");
const testing = std.testing;
const test_gpa = testing.allocator;

test "face features chain coordinate selection with tagged caps and recessed inner faces" {
    var scene: scene_mod.Scene = .{ .strict_manifold = true };
    defer scene.deinit(test_gpa);
    var diag: scene_mod.Diagnostic = .empty;
    defer diag.deinit(test_gpa);
    try @import("root.zig").run(test_gpa, &scene,
        \\raised = box(2) | extrude(faces="z>0.75", d=1)
        \\tray = inset(raised, "tag:cap", amount=0.25, depth=-0.25)
    , &diag);
    const mesh = scene.getPart("tray") orelse return error.MissingPart;
    var inv = try fm.Invariants.compute(test_gpa, mesh);
    defer inv.deinit(test_gpa);
    try testing.expect(inv.isValidSolid());
    try testing.expectApproxEqAbs(@as(f64, 3), inv.size[2], 1e-12);
    const inner = mesh.findTag("inner").?;
    for (mesh.faces.items, 0..) |*face, fi| {
        if (!face.hasTag(inner)) continue;
        try testing.expect(face.hasTag(mesh.findTag("cap").?));
        for (mesh.faceCorners(fi)) |v|
            try testing.expectApproxEqAbs(@as(f64, 1.75), mesh.verts.items[v].z, 1e-12);
        break;
    } else return error.MissingInnerFace;

    try testing.expectError(error.OpFailed, @import("root.zig").run(test_gpa, &scene,
        \\raised = box(4); missing = tray | extrude("tag:absent", 1)
    , &diag));
    try testing.expect(std.mem.endsWith(u8, diag.message, "face selector matched 0 faces"));
    try testing.expectApproxEqAbs(@as(f64, 2), scene.getPart("raised").?.aabb().size().x, 1e-12);
}

test "subsurf and subdiv bind booleans and explicit dihedral angles" {
    var scene: scene_mod.Scene = .{ .strict_manifold = true };
    defer scene.deinit(test_gpa);
    var diag: scene_mod.Diagnostic = .empty;
    defer diag.deinit(test_gpa);
    try @import("root.zig").run(test_gpa, &scene,
        \\sharp = box(2) | subsurf(level=2, crease=true)
        \\smooth = subdiv(box(2), 1, 100)
        \\numeric = subdiv(box(2), crease=40)
        \\unchanged = box(2) | subsurf(n=-1, crease=false)
    , &diag);
    const sharp = scene.getPart("sharp").?;
    const smooth = scene.getPart("smooth").?;
    const numeric = scene.getPart("numeric").?;
    const unchanged = scene.getPart("unchanged").?;
    try testing.expectEqual(@as(usize, 96), sharp.faces.items.len);
    try testing.expectEqual(@as(usize, 24), smooth.faces.items.len);
    try testing.expectEqual(@as(usize, 6), unchanged.faces.items.len);
    try testing.expect(sharp.aabb().size().eql(unchanged.aabb().size()));
    try testing.expectApproxEqAbs(@as(f64, -5.0 / 9.0), smooth.verts.items[0].z, 1e-12);
    try testing.expect(numeric.verts.items[0].eql(unchanged.verts.items[0]));
}
