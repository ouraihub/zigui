const std = @import("std");
const Mesh = @import("zigui_forma_mesh").Mesh;
const surface = @import("zigui_forma_modeling").surface_features;
const value = @import("value.zig");
const Args = value.Args;
const Ctx = value.Ctx;

pub fn apply(mesh: *Mesh, name: []const u8, args: *const Args, ctx: Ctx, op_id: u32) value.Error!bool {
    const eq = std.mem.eql;
    if (eq(u8, name, "smooth")) {
        const angle = try args.num(ctx, 0, &.{"angle"}, 35);
        const weighted = if (args.kwarg("weighted") orelse args.posAt(1)) |arg| try ctx.boolean(arg) else true;
        surface.smooth(mesh, angle, weighted) catch |e| return featureError(ctx, e);
    } else if (eq(u8, name, "flat")) {
        surface.flat(mesh);
    } else if (eq(u8, name, "unwrap") or eq(u8, name, "uv")) {
        const angle = try args.num(ctx, 0, &.{"angle"}, 45);
        const margin = try args.num(ctx, 1, &.{"margin"}, 0.01);
        surface.unwrap(ctx.gpa, mesh, angle, margin) catch |e| return featureError(ctx, e);
    } else {
        const replacement = if (eq(u8, name, "decimate") or eq(u8, name, "lod")) blk: {
            const ratio = try args.num(ctx, 0, &.{"ratio"}, 0.5);
            const target = if (args.anyKw(&.{ "faces", "target_faces" })) |arg| count: {
                const num = try ctx.num(arg);
                if (!std.math.isFinite(num)) return ctx.fail(error.InvalidValue, "target face count must be finite", .{});
                break :count value.toCount(num);
            } else null;
            break :blk surface.decimate(ctx.gpa, mesh, ratio, target, op_id) catch |e| return featureError(ctx, e);
        } else if (eq(u8, name, "solidify")) blk: {
            const thickness = try args.num(ctx, 0, &.{ "t", "thickness" }, null);
            const offset = try args.num(ctx, 1, &.{"offset"}, -1);
            const open_top = if (args.kwarg("open_top") orelse args.posAt(2)) |arg| try ctx.boolean(arg) else false;
            break :blk surface.solidify(ctx.gpa, mesh, thickness, offset, open_top, op_id) catch |e| return featureError(ctx, e);
        } else return false;
        mesh.deinit(ctx.gpa);
        mesh.* = replacement;
    }
    return true;
}

fn featureError(ctx: Ctx, err: surface.Error) value.Error {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    const message: []const u8 = switch (err) {
        error.EmptyMesh => "mesh has no faces",
        error.InvalidSurface => "invalid surface topology or geometry",
        error.InvalidThickness => "thickness must be finite and nonzero",
        error.InvalidOffset => "offset must be finite",
        error.InvalidAngle => "angle must be finite",
        error.InvalidMargin => "margin must be finite",
        error.InvalidRatio => "ratio must be finite",
        error.ImpossibleOffset => "thickness collapses or intersects the offset surface",
        else => @errorName(err),
    };
    return ctx.fail(error.InvalidValue, "{s}", .{message});
}

test "surface calls preserve UV seams through flat shading and roll back a failed offset" {
    const gpa = std.testing.allocator;
    const scenes = @import("zigui_forma_scene");
    var scene: scenes.Scene = .{ .strict_manifold = true };
    defer scene.deinit(gpa);
    var diag: scenes.Diagnostic = .empty;
    defer diag.deinit(gpa);
    try @import("root.zig").run(gpa, &scene,
        \\model = box(2) | solidify(t=0.2, open_top=true) | smooth(angle=100, weighted=false) | uv(margin=0.02)
        \\sharp = flat(model)
        \\light = lod(sphere(1, segs=12), target_faces=96)
    , &diag);
    const model = scene.getPart("model").?;
    const sharp = scene.getPart("sharp").?;
    try std.testing.expect(model.faces.items[0].smooth != null);
    try std.testing.expect(sharp.faces.items[0].smooth == null);
    try std.testing.expect(sharp.corner_uvs.items[0] != null);
    try std.testing.expectEqualSlices(?Mesh.Uv, model.corner_uvs.items, sharp.corner_uvs.items);
    try std.testing.expectEqual(@as(usize, 96), scene.getPart("light").?.faces.items.len);
    try std.testing.expectError(error.InvalidValue, @import("root.zig").run(gpa, &scene,
        \\model = box(2) | solidify(0)
    , &diag));
    try std.testing.expect(scene.getPart("model").?.hasUvs());
}
