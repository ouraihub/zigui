//! Argument binding shared by transform pipeline and function calls.
const std = @import("std");
const geom = @import("zigui_forma_mesh");
const transforms = @import("zigui_forma_modeling").mesh_transforms;
const value = @import("value.zig");
const Mesh = geom.Mesh;
const Vec3 = geom.Vec3;
const Args = value.Args;
const Ctx = value.Ctx;

const names = std.StaticStringMap(enum { deform, bisect, remesh }).initComptime(.{
    .{ "deform", .deform }, .{ "bisect", .bisect }, .{ "remesh", .remesh },
});

/// Replace mesh only on success. Return false for operations outside this family.
pub fn apply(mesh: *Mesh, name: []const u8, args: *const Args, ctx: Ctx, op_id: u32) value.Error!bool {
    const op = names.get(name) orelse return false;
    const result = switch (op) {
        .deform => try deform(mesh, args, ctx, op_id),
        .bisect => try bisect(mesh, args, ctx, op_id),
        .remesh => try remesh(mesh, args, ctx, op_id),
    };
    mesh.deinit(ctx.gpa);
    mesh.* = result;
    return true;
}

fn failure(ctx: Ctx, err: transforms.Error) value.Error {
    if (err == error.OutOfMemory) return err;
    return ctx.fail(err, "{s}", .{@errorName(err)});
}

fn axis(ctx: Ctx, arg: ?*const value.Value) value.Error!transforms.Axis {
    const text = if (arg) |v| try ctx.str(v) else return .z;
    if (text.len == 1) switch (std.ascii.toLower(text[0])) {
        'x' => return .x,
        'y' => return .y,
        'z' => return .z,
        else => {},
    };
    return ctx.fail(error.InvalidValue, "axis must be x, y, or z", .{});
}

fn deform(mesh: *const Mesh, args: *const Args, ctx: Ctx, op_id: u32) value.Error!Mesh {
    const mode = try ctx.str(args.kwarg("mode") orelse args.posAt(0) orelse
        return ctx.fail(error.Argument, "missing deform mode", .{}));
    const eq = std.ascii.eqlIgnoreCase;
    const second = args.posAt(1);
    if (eq(mode, "curve")) {
        // A positional list is the path, not the axis. With a keyword path, axis can still be positional.
        const axis_first = if (second) |v| v.* == .str else false;
        const path_arg = args.kwarg("path") orelse (if (axis_first) args.posAt(2) else second) orelse
            return ctx.fail(error.Argument, "curve requires path=[(x,y,z), ...]", .{});
        const path = try ctx.vec3List(path_arg);
        defer ctx.gpa.free(path);
        if (path.len > transforms.max_curve_points)
            return ctx.fail(error.LimitExceeded, "curve accepts at most {d} path points", .{transforms.max_curve_points});
        if (path.len < 2) return ctx.fail(error.InvalidValue, "curve requires at least two path points", .{});
        const along = try axis(ctx, args.kwarg("axis") orelse (if (axis_first) second else args.posAt(2)));
        return transforms.deformCurve(ctx.gpa, mesh, path, along, op_id) catch |err| return failure(ctx, err);
    }
    if (eq(mode, "lattice")) {
        const arg = args.kwarg("corners") orelse second orelse
            return ctx.fail(error.Argument, "lattice requires corners=[(x,y,z), ...]", .{});
        const corners = try ctx.vec3List(arg);
        defer ctx.gpa.free(corners);
        if (corners.len != 8) return ctx.fail(error.InvalidValue, "lattice requires exactly eight corner points", .{});
        return transforms.deformLattice(ctx.gpa, mesh, corners[0..8].*, op_id) catch |err| return failure(ctx, err);
    }
    const simple: transforms.SimpleMode = if (eq(mode, "bend")) .bend else if (eq(mode, "twist")) .twist else if (eq(mode, "taper")) .taper else
        return ctx.fail(error.InvalidValue, "unknown deform mode '{s}' (expected bend, twist, taper, curve, or lattice)", .{mode});
    const along = try axis(ctx, args.kwarg("axis") orelse second);
    const third = args.posAt(2);
    const angle_arg = args.kwarg("angle") orelse (if (simple != .taper) third else null);
    const factor_arg = args.kwarg("factor") orelse (if (simple == .taper) third else null);
    const angle = if (angle_arg) |v| try ctx.num(v) else 45;
    const factor = if (factor_arg) |v| try ctx.num(v) else 0.5;
    if (!std.math.isFinite(angle) or !std.math.isFinite(factor))
        return ctx.fail(error.InvalidValue, "angle and factor must be finite", .{});
    const steps = try args.num(ctx, 3, &.{"subdivs"}, 0);
    if (!std.math.isFinite(steps) or steps < 0)
        return ctx.fail(error.InvalidValue, "subdivs must be finite and non-negative", .{});
    return transforms.deformSimple(ctx.gpa, mesh, simple, along, angle, factor, value.toCount(steps), op_id) catch |err|
        return failure(ctx, err);
}

fn bisect(mesh: *const Mesh, args: *const Args, ctx: Ctx, op_id: u32) value.Error!Mesh {
    const normal: Vec3 = if (args.kwarg("normal") orelse args.posAt(0)) |v| try ctx.vec3(v) else .unit_z;
    if (!normal.isFinite() or normal.eql(.zero)) return ctx.fail(error.InvalidValue, "normal must be finite and non-zero", .{});
    const offset = try args.num(ctx, 1, &.{"offset"}, 0);
    if (!std.math.isFinite(offset)) return ctx.fail(error.InvalidValue, "offset must be finite", .{});
    const clear_inner = if (args.kwarg("clear_inner") orelse args.posAt(2)) |v| try ctx.boolean(v) else false;
    const cap = if (args.kwarg("cap") orelse args.posAt(3)) |v| try ctx.boolean(v) else true;
    return transforms.bisect(ctx.gpa, mesh, normal, offset, clear_inner, cap, op_id) catch |err| return failure(ctx, err);
}

fn remesh(mesh: *const Mesh, args: *const Args, ctx: Ctx, op_id: u32) value.Error!Mesh {
    const size = try args.num(ctx, 0, &.{ "voxel_size", "size" }, 0);
    if (!std.math.isFinite(size) or size < 0) return ctx.fail(error.InvalidValue, "voxel_size must be finite and non-negative", .{});
    return transforms.remeshVoxel(ctx.gpa, mesh, size, op_id) catch |err| return failure(ctx, err);
}

test "bisect keywords select retained side and open rim; validation leaves input unchanged" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const Diagnostic = @import("zigui_forma_scene").Diagnostic;
    var diag: Diagnostic = .empty;
    defer diag.deinit(gpa);
    const ctx: Ctx = .{ .gpa = gpa, .diag = &diag, .text = "| bisect()" };
    var mesh = try @import("zigui_forma_modeling").primitives.box(gpa, 2, 2, 2, 1);
    defer mesh.deinit(gpa);
    var kw = [_]Args.Kw{
        .{ .name = "offset", .value = .{ .num = 0.4 } },
        .{ .name = "clear_inner", .value = .{ .boolean = true } },
        .{ .name = "cap", .value = .{ .str = "no" } },
    };
    const args: Args = .{ .kw = .fromOwnedSlice(&kw) };
    try testing.expectError(error.TypeMismatch, apply(&mesh, "bisect", &args, ctx, 2));
    try testing.expectEqual(@as(f64, -1), mesh.aabb().min.z);
    kw[2].value = .{ .boolean = false };
    _ = try apply(&mesh, "bisect", &args, ctx, 2);
    try testing.expectApproxEqAbs(@as(f64, 0.4), mesh.aabb().min.z, 1e-12);
    var inv = try geom.Invariants.compute(gpa, &mesh);
    defer inv.deinit(gpa);
    try testing.expect(inv.boundary_edges > 0 and inv.non_manifold_edges == 0);
}

test "curve accepts a positional path followed by axis and ignores unrelated operations" {
    const testing = std.testing;
    const gpa = testing.allocator;
    var diag: @import("zigui_forma_scene").Diagnostic = .empty;
    defer diag.deinit(gpa);
    const ctx: Ctx = .{ .gpa = gpa, .diag = &diag, .text = "| deform()" };
    var mesh = try @import("zigui_forma_modeling").primitives.box(gpa, 2, 0.4, 0.6, 1);
    defer mesh.deinit(gpa);
    var start = [_]value.Value{ .{ .num = 3 }, .{ .num = 4 }, .{ .num = 5 } };
    var end = [_]value.Value{ .{ .num = 7 }, .{ .num = 4 }, .{ .num = 5 } };
    var path = [_]value.Value{ .{ .list = &start }, .{ .list = &end } };
    var pos = [_]value.Value{ .{ .str = "CURVE" }, .{ .list = &path }, .{ .str = "X" } };
    const args: Args = .{ .pos = .fromOwnedSlice(&pos) };
    try testing.expect(!(try apply(&mesh, "move", &args, ctx, 2)));
    try testing.expectEqual(@as(f64, -1), mesh.aabb().min.x);
    try testing.expect(try apply(&mesh, "deform", &args, ctx, 2));
    try testing.expectApproxEqAbs(@as(f64, 3), mesh.aabb().min.x, 1e-12);
    try testing.expectApproxEqAbs(@as(f64, 7), mesh.aabb().max.x, 1e-12);
    try testing.expectApproxEqAbs(@as(f64, 4), mesh.aabb().center().y, 1e-12);
}
