//! Argument binding for solid operations shared by pipeline and function calls.

const std = @import("std");
const geom = @import("zigui_forma_mesh");
const modeling = @import("zigui_forma_modeling");
const value = @import("value.zig");
const Error = value.Error;
const Args = value.Args;
const Ctx = value.Ctx;
const Mesh = geom.Mesh;
const Vec3 = geom.Vec3;

const Op = enum { add, cut, intersect, bevel, shell, linear, radial, mirror };
const names = std.StaticStringMap(Op).initComptime(.{
    .{ "add", .add },               .{ "union", .add },
    .{ "cut", .cut },               .{ "sub", .cut },
    .{ "diff", .cut },              .{ "intersect", .intersect },
    .{ "bevel", .bevel },           .{ "shell", .shell },
    .{ "pattern_linear", .linear }, .{ "array", .linear },
    .{ "pattern_radial", .radial }, .{ "radial", .radial },
    .{ "mirror", .mirror },
});

/// Return false only for names outside this operation family.
pub fn apply(mesh: *Mesh, name: []const u8, args: *const Args, ctx: Ctx, op_id: u32) Error!bool {
    const op = names.get(name) orelse return false;
    const result = switch (op) {
        .add => try boolean(mesh, args, ctx, .add, op_id),
        .cut => try boolean(mesh, args, ctx, .cut, op_id),
        .intersect => try boolean(mesh, args, ctx, .intersect, op_id),
        .bevel => try bevel(mesh, args, ctx, op_id),
        .shell => try shell(mesh, args, ctx, op_id),
        .linear, .radial => try pattern(mesh, args, ctx, op == .radial, op_id),
        .mirror => try mirror(mesh, args, ctx, op_id),
    };
    mesh.deinit(ctx.gpa);
    mesh.* = result;
    return true;
}

fn operationFailure(ctx: Ctx, err: Error) Error {
    if (err == error.OutOfMemory) return err;
    return ctx.fail(err, "{s}", .{@errorName(err)});
}

fn boolean(
    mesh: *const Mesh,
    args: *const Args,
    ctx: Ctx,
    kind: modeling.boolean.Kind,
    op_id: u32,
) Error!Mesh {
    const operand = args.posAt(0) orelse args.kwarg("other") orelse
        return ctx.fail(error.Argument, "missing operand", .{});
    const tool = try ctx.mesh(operand);
    if (args.kwarg("at")) |arg| {
        const points = try ctx.vec3List(arg);
        defer ctx.gpa.free(points);
        if (points.len > 512) return ctx.fail(error.LimitExceeded, "at accepts 512 points", .{});
        return applyAt(mesh, tool, kind, points, ctx, op_id);
    }
    return modeling.boolean.apply(ctx.gpa, mesh, tool, kind, op_id) catch |err|
        return operationFailure(ctx, err);
}

fn applyAt(
    mesh: *const Mesh,
    tool: *const Mesh,
    kind: modeling.boolean.Kind,
    points: []const Vec3,
    ctx: Ctx,
    op_id: u32,
) Error!Mesh {
    const gpa = ctx.gpa;
    var result = try mesh.clone(gpa);
    errdefer result.deinit(gpa);
    if (points.len == 0) return result;
    var instance = try tool.clone(gpa);
    defer instance.deinit(gpa);
    for (points) |point| {
        if (!point.isFinite()) return ctx.fail(error.InvalidValue, "invalid tool placement", .{});
        @memcpy(instance.verts.items, tool.verts.items);
        instance.translate(point);
        const next = modeling.boolean.apply(gpa, &result, &instance, kind, op_id) catch |err|
            return operationFailure(ctx, err);
        result.deinit(gpa);
        result = next;
        if (result.faces.items.len == 0 and kind != .add) break;
    }
    return result;
}

fn bevel(mesh: *const Mesh, args: *const Args, ctx: Ctx, op_id: u32) Error!Mesh {
    const arg = args.kwarg("edges") orelse args.posAt(0) orelse
        return ctx.fail(error.Argument, "missing edges selector", .{});
    const text = std.mem.trim(u8, try ctx.str(arg), " \t\r\n");
    const selection = parseBevelSelection(text) orelse
        return ctx.fail(error.InvalidValue, "unknown edge selector '{s}'", .{text});
    const width = try args.num(ctx, 1, &.{ "w", "width", "r", "radius" }, null);
    const segments = value.toCount(try args.num(ctx, 2, &.{ "segs", "segments" }, 1));
    if (std.math.isNan(selection.angle) or selection.angle > 180)
        return ctx.fail(error.OpFailed, "bevel: edge selector matched 0 edges", .{});
    return modeling.bevel.applyWithSharpAngle(ctx.gpa, mesh, selection.kind, width, segments, op_id, @max(0, selection.angle)) catch |err|
        return operationFailure(ctx, err);
}

const bevel_selectors = std.StaticStringMap(modeling.bevel.Selector).initComptime(.{
    .{ "all", .all },               .{ "*", .all },
    .{ "vertical", .vertical },     .{ "vert", .vertical },
    .{ "horizontal", .horizontal }, .{ "horiz", .horizontal },
    .{ "top_rim", .top_rim },       .{ "top", .top_rim },
    .{ "top_edges", .top_rim },     .{ "bottom_rim", .bottom_rim },
    .{ "bottom", .bottom_rim },     .{ "bot_rim", .bottom_rim },
    .{ "outer_rim", .outer_rim },   .{ "rim", .outer_rim },
    .{ "rims", .outer_rim },        .{ "top_and_bottom", .outer_rim },
    .{ "sharp", .sharp },           .{ "boundary", .boundary },
});

const BevelSelection = struct { kind: modeling.bevel.Selector, angle: f64 = 35 };

pub fn parseBevelSelection(text: []const u8) ?BevelSelection {
    var buf: [14]u8 = undefined; // top_and_bottom
    if (text.len <= buf.len) {
        if (bevel_selectors.get(std.ascii.lowerString(buf[0..text.len], text))) |kind|
            return .{ .kind = kind };
    }
    for ([_][]const u8{ "sharp:", "dihedral>" }) |prefix| {
        if (std.mem.startsWith(u8, text, prefix)) {
            const angle = std.fmt.parseFloat(f64, text[prefix.len..]) catch return null;
            return .{ .kind = .sharp, .angle = angle };
        }
    }
    return null;
}

fn shell(mesh: *const Mesh, args: *const Args, ctx: Ctx, op_id: u32) Error!Mesh {
    const thickness = try args.num(ctx, 0, &.{ "t", "thickness", "wall" }, null);
    const open = if (args.kwarg("open_top") orelse args.posAt(1)) |a| try ctx.boolean(a) else true;
    return modeling.shell.apply(ctx.gpa, mesh, thickness, open, op_id) catch |err|
        return operationFailure(ctx, err);
}

fn pattern(mesh: *const Mesh, args: *const Args, ctx: Ctx, radial: bool, op_id: u32) Error!Mesh {
    const count = value.toCount(try args.num(ctx, 0, &.{ "count", "n" }, null));
    if (!radial) {
        const step_arg = args.kwarg("step") orelse args.posAt(1) orelse
            return ctx.fail(error.Argument, "missing step (dx,dy,dz)", .{});
        const step = try ctx.vec3(step_arg);
        const fuse = try unionFlag(args, ctx, args.posAt(2));
        return modeling.pattern.linear(ctx.gpa, mesh, count, step, fuse, op_id) catch |err|
            return operationFailure(ctx, err);
    }
    const second = args.posAt(1);
    const second_is_flag = if (second) |arg| arg.* == .boolean else false;
    const radius_arg = args.anyKw(&.{ "r", "radius" }) orelse if (second_is_flag) null else second;
    const radius = if (radius_arg) |r| try ctx.num(r) else 0;
    const axis_text = if (args.kwarg("axis")) |a| try ctx.str(a) else "z";
    const axis: modeling.placement.Axis = if (axis_text.len == 0) .z else switch (std.ascii.toLower(axis_text[0])) {
        'x' => .x,
        'y' => .y,
        'z' => .z,
        else => return ctx.fail(error.InvalidValue, "expected radial axis x, y, or z", .{}),
    };
    const fuse = try unionFlag(args, ctx, if (second_is_flag) second else args.posAt(2));
    return modeling.pattern.radial(ctx.gpa, mesh, count, radius, axis, fuse, op_id) catch |err|
        return operationFailure(ctx, err);
}

fn mirror(mesh: *const Mesh, args: *const Args, ctx: Ctx, op_id: u32) Error!Mesh {
    const axis = if (args.kwarg("axis") orelse args.posAt(0)) |arg| try ctx.str(arg) else "x";
    if (axis.len != 1) return ctx.fail(error.InvalidValue, "expected mirror axis x, y, or z", .{});
    const scale: Vec3 = switch (std.ascii.toLower(axis[0])) {
        'x' => .init(-1, 1, 1),
        'y' => .init(1, -1, 1),
        'z' => .init(1, 1, -1),
        else => return ctx.fail(error.InvalidValue, "expected mirror axis x, y, or z", .{}),
    };
    const fuse = if (args.kwarg("union") orelse args.posAt(1)) |arg| try ctx.boolean(arg) else false;
    var reflected = try mesh.clone(ctx.gpa);
    reflected.scaleBy(scale);
    if (!fuse) return reflected;
    defer reflected.deinit(ctx.gpa);
    return modeling.boolean.apply(ctx.gpa, mesh, &reflected, .add, op_id) catch |err|
        return operationFailure(ctx, err);
}

fn unionFlag(args: *const Args, ctx: Ctx, pos: ?*const value.Value) Error!bool {
    return if (args.kwarg("union") orelse pos) |arg| ctx.boolean(arg) else true;
}
