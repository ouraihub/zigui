//! Pipe bindings for curve samplers and profile primitives. Placement belongs to calls.zig.
const std = @import("std");
const Evaluator = @import("Evaluator.zig");
const value = @import("value.zig");
const profile = @import("zigui_forma_modeling").profile_prims;
const mesh = @import("zigui_forma_mesh");
const Vec3 = mesh.Vec3;
const Allocator = std.mem.Allocator;
const Error = value.Error;
const Value = value.Value;
const Args = value.Args;
const Ctx = value.Ctx;
const Point = [2]f64;

const Kind = enum { bezier, nurbs, revolve, tube, arc_tube, sweep, extrude2d, text3d };

/// Borrows args and returns an owned value, or null if the function is not handled here.
/// arc_tube consumes center/at; extrude2d consumes z0. Do not reapply those in placement.
pub fn apply(ev: *Evaluator, name: []const u8, args: *const Args, ctx: Ctx, op_id: u32) Error!?Value {
    const kind: Kind = if (std.mem.eql(u8, name, "bspline")) .nurbs else if (std.mem.eql(u8, name, "text")) .text3d else std.meta.stringToEnum(Kind, name) orelse return null;
    var arena = std.heap.ArenaAllocator.init(ctx.gpa);
    defer arena.deinit();
    const scratch = arena.allocator();
    const point_names = &.{ "points", "pts" };
    const gpa = ctx.gpa;
    const result: profile.Error!mesh.Mesh = switch (kind) {
        .bezier, .nurbs => {
            const control = try required(args, ctx, 0, point_names);
            const pts = try path(scratch, ctx, control, if (kind == .bezier) 64 else 128);
            const sampled = if (kind == .bezier) sampled: {
                const n = try segments(ev, args, ctx, 1, "bezier", 24, 4, 128);
                break :sampled profile.bezier(scratch, pts, n);
            } else sampled: {
                const degree = value.toCount(try args.num(ctx, 1, &.{ "degree", "deg" }, 3));
                const n = try segments(ev, args, ctx, 2, "nurbs", 32, 4, 128);
                const weights = if (args.kwarg("weights")) |raw| weights: {
                    const items = try list(ctx, raw, "weights must be a list of numbers");
                    // The reference uses at most one weight per control point; surplus entries are ignored.
                    const w = try scratch.alloc(f64, @min(items.len, pts.len));
                    for (items, 0..) |*item, i| {
                        const number = try ctx.num(item);
                        if (i < w.len) w[i] = number;
                    }
                    break :weights w;
                } else null;
                break :sampled profile.nurbs(scratch, pts, weights, degree, n);
            };
            return try sampledList(gpa, sampled catch |err| return featureError(ctx, err));
        },
        .revolve => blk: {
            const points = try polygon(scratch, ctx, try required(args, ctx, 0, &.{ "profile", "points", "pts" }));
            const n = try segments(ev, args, ctx, 1, "revolve", 32, 6, 128);
            break :blk profile.revolve(gpa, points, n, op_id);
        },
        .tube => blk: {
            const pts = try path(scratch, ctx, try required(args, ctx, 0, point_names), 256);
            const radius = try args.num(ctx, 1, &.{ "r", "radius" }, 0.08);
            const n = try segments(ev, args, ctx, 2, "tube", 12, 6, 64);
            break :blk profile.tube(gpa, pts, radius, n, try closed(args, ctx), op_id);
        },
        .arc_tube => blk: {
            const center: Vec3 = if (args.anyKw(&.{ "center", "at" }) orelse args.posAt(0)) |v| try ctx.vec3(v) else .zero;
            const rx = try args.num(ctx, 1, &.{ "rx", "r_x" }, null);
            const rz = try args.num(ctx, 2, &.{ "rz", "r_z" }, rx);
            const start = try args.num(ctx, 3, &.{ "start", "start_deg", "a0" }, -90);
            const end = try args.num(ctx, 4, &.{ "end", "end_deg", "a1" }, 90);
            const r = try args.num(ctx, 5, &.{ "r", "tube_r", "radius" }, 0.08);
            const n = value.toCount(try args.num(ctx, 6, &.{ "segs", "segments", "arc_segs" }, 16));
            try warnClamped(ev, "arc_tube", n, 4, 128);
            break :blk profile.arcTube(gpa, center, rx, rz, start, end, r, n, op_id);
        },
        .sweep => blk: {
            const pts = try polygon(scratch, ctx, try required(args, ctx, 0, &.{"profile"}));
            const rail = try path(scratch, ctx, try required(args, ctx, 1, &.{"path"}), 256);
            const scale_end = if (args.anyKw(&.{ "scale_end", "taper" })) |v| try ctx.num(v) else 1;
            const twist = if (args.anyKw(&.{ "twist", "twist_deg" })) |v| try ctx.num(v) else 0;
            break :blk profile.sweep(gpa, pts, rail, scale_end, twist, try closed(args, ctx), op_id);
        },
        .extrude2d => blk: {
            const pts = try polygon(scratch, ctx, try required(args, ctx, 0, point_names));
            const z0 = try args.num(ctx, 1, &.{"z0"}, 0);
            const z1 = try args.num(ctx, 2, &.{"z1"}, 1);
            const holes: []const []const Point = if (args.kwarg("holes")) |v| holes: {
                const items = try list(ctx, v, "holes must be a list of 2D polygons");
                if (items.len > 32) return ctx.fail(error.LimitExceeded, "extrude2d supports at most 32 holes", .{});
                const loops = try scratch.alloc([]const Point, items.len);
                for (items, loops) |*item, *loop| loop.* = try polygon(scratch, ctx, item);
                break :holes loops;
            } else &.{};
            break :blk profile.extrude2d(gpa, pts, holes, z0, z1, op_id);
        },
        .text3d => blk: {
            const text = try ctx.str(try required(args, ctx, 0, &.{"text"}));
            const h = try args.num(ctx, 1, &.{ "size", "h", "height" }, 0.5);
            const depth = try args.num(ctx, 2, &.{ "depth", "d", "t" }, 0.1);
            break :blk profile.text3d(gpa, text, h, depth, op_id);
        },
    };
    return .{ .mesh = result catch |err| return featureError(ctx, err) };
}

fn featureError(ctx: Ctx, err: profile.Error) Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.TooManyControlPoints => ctx.fail(error.LimitExceeded, "too many control points", .{}),
        error.TooManyPathPoints => ctx.fail(error.LimitExceeded, "path exceeds 256 points", .{}),
        error.TooManyHoles => ctx.fail(error.LimitExceeded, "extrude2d supports at most 32 holes", .{}),
        error.TextTooLong => ctx.fail(error.LimitExceeded, "text3d supports at most 64 characters", .{}),
        error.InvalidDimension => ctx.fail(error.InvalidValue, "invalid primitive dimensions", .{}),
        error.TooFewControlPoints => ctx.fail(error.InvalidValue, "curve requires at least 2 control points", .{}),
        error.NonFinitePoint => ctx.fail(error.InvalidValue, "non-finite point", .{}),
        error.NonFiniteWeight => ctx.fail(error.InvalidValue, "non-finite weight", .{}),
        error.DegenerateProfile => ctx.fail(error.InvalidValue, "degenerate revolution profile", .{}),
        error.TooFewPathPoints => ctx.fail(error.InvalidValue, "path requires at least 2 points (3 for closed paths)", .{}),
        error.DuplicatePathPoint => ctx.fail(error.InvalidValue, "path contains duplicate adjacent points", .{}),
        error.ReversingPath => ctx.fail(error.InvalidValue, "path reverses direction at a point", .{}),
        error.InvalidArc => ctx.fail(error.InvalidValue, "arc requires finite radii and a nonzero angular span", .{}),
        error.InvalidPolygon => ctx.fail(error.InvalidValue, "expected a simple polygon with non-touching interior holes", .{}),
        error.EmptyText => ctx.fail(error.InvalidValue, "text3d requires non-empty text", .{}),
        error.NoVisibleGlyphs => ctx.fail(error.InvalidValue, "text3d produced no visible glyphs", .{}),
        error.InvalidUtf8 => ctx.fail(error.InvalidValue, "text3d requires valid UTF-8", .{}),
        else => ctx.fail(error.InvalidValue, "{s}", .{@errorName(err)}),
    };
}

fn required(args: *const Args, ctx: Ctx, index: usize, keys: []const []const u8) Error!*const Value {
    return args.anyKw(keys) orelse args.posAt(index) orelse
        return ctx.fail(error.Argument, "missing argument '{s}' (pos {d})", .{ keys[0], index });
}

fn list(ctx: Ctx, raw: *const Value, comptime msg: []const u8) Error![]const Value {
    return if (raw.* == .list) raw.list else ctx.fail(error.TypeMismatch, msg, .{});
}

fn polygon(scratch: Allocator, ctx: Ctx, raw: *const Value) Error![]const Point {
    const items = try list(ctx, raw, "expected a list of (x,y) pairs");
    const points = try scratch.alloc(Point, items.len);
    for (items, points) |*item, *point| {
        if (item.* != .list or item.list.len != 2) return ctx.fail(error.TypeMismatch, "expected (x,y) pair", .{});
        point.* = .{ try ctx.num(&item.list[0]), try ctx.num(&item.list[1]) };
    }
    return points;
}

fn path(scratch: Allocator, ctx: Ctx, raw: *const Value, max: usize) Error![]const Vec3 {
    const items = try list(ctx, raw, "expected a list of (x,y,z) triples");
    if (items.len > max) return ctx.fail(error.LimitExceeded, "at most {d} points", .{max});
    if (items.len == 3 and items[0] == .num) {
        const point = try ctx.vec3(raw);
        const points = try scratch.alloc(Vec3, 1);
        points[0] = point;
        return points;
    }
    const points = try scratch.alloc(Vec3, items.len);
    for (items, points) |*item, *point| point.* = try ctx.vec3(item);
    return points;
}

fn closed(args: *const Args, ctx: Ctx) Error!bool {
    return if (args.kwarg("closed")) |v| ctx.boolean(v) else false;
}

fn segments(ev: *Evaluator, args: *const Args, ctx: Ctx, index: usize, name: []const u8, default: f64, lo: usize, hi: usize) Error!usize {
    const n = value.toCount(try args.num(ctx, index, &.{ "segs", "segments" }, default));
    try warnClamped(ev, name, n, lo, hi);
    return n;
}

fn warnClamped(ev: *Evaluator, name: []const u8, requested: usize, lo: usize, hi: usize) Error!void {
    if (requested >= lo and requested <= hi) return;
    const warning = try std.fmt.allocPrint(ev.gpa, "{s}: segs={d} clamped to {d} (supported range {d}..={d})", .{
        name, requested, std.math.clamp(requested, lo, hi), lo, hi,
    });
    defer ev.gpa.free(warning);
    try ev.scene.addWarning(ev.gpa, warning);
}

fn sampledList(gpa: Allocator, points: []const Vec3) Error!Value {
    const items = try gpa.alloc(Value, points.len);
    var count: usize = 0;
    errdefer {
        for (items[0..count]) |*item| item.deinit(gpa);
        gpa.free(items);
    }
    for (points, items) |p, *item| {
        const triple = try gpa.alloc(Value, 3);
        triple[0] = .{ .num = p.x };
        triple[1] = .{ .num = p.y };
        triple[2] = .{ .num = p.z };
        item.* = .{ .list = triple };
        count += 1;
    }
    return .{ .list = items };
}

test "profile placement preserves extrusion elevation and the arc center" {
    const lang = @import("root.zig");
    const scene_mod = @import("zigui_forma_scene");
    const gpa = std.testing.allocator;
    var scene: scene_mod.Scene = .{ .strict_manifold = true };
    defer scene.deinit(gpa);
    var diag: scene_mod.Diagnostic = .empty;
    defer diag.deinit(gpa);
    try lang.run(gpa, &scene,
        \\plate = extrude2d([(0,0),(2,0),(2,2),(0,2)],z0=2,z1=4,at=(0,0,10))
        \\arc = arc_tube(at=(3,5,7),rx=2,arc_segs=4)
        \\path = bspline([(0,0,0),(0,0,2)],deg=1,segs=4)
        \\rail = sweep([(0,0),(1,0),(1,1),(0,1)],path,taper=0.5,twist_deg=90)
    , &diag);
    try std.testing.expectEqual(@as(f64, 12), scene.getPart("plate").?.aabb().min.z);
    try std.testing.expectApproxEqAbs(@as(f64, 5), scene.getPart("arc").?.aabb().center().y, 1e-12);
    const rail = scene.getPart("rail").?;
    const end = rail.verts.items[rail.verts.items.len - 3];
    try std.testing.expectApproxEqAbs(@as(f64, 0), end.x, 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, -0.5), end.y, 1e-12);
    try std.testing.expectEqual(@as(f64, 2), end.z);
    try std.testing.expectError(error.TypeMismatch, lang.run(gpa, &scene, "tube([(0,0,0), (1,1)])", &diag));
}
