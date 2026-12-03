//! 函数调用 `name(...)`：数学函数、场景操作、管道操作的函数写法和基本体。

const std = @import("std");
const forma_mesh = @import("zigui_forma_mesh");
const forma_modeling = @import("zigui_forma_modeling");
const Evaluator = @import("Evaluator.zig");
const value = @import("value.zig");
const kwargs = @import("kwargs.zig");
const pipe_ops = @import("pipe_ops.zig");

const Mesh = forma_mesh.Mesh;
const Vec3 = forma_mesh.Vec3;
const prim = forma_modeling.primitives;
const Value = value.Value;
const Args = value.Args;
const Ctx = value.Ctx;
const Error = value.Error;

pub const max_batch_points = 512;

const pipe_forms = [_][]const u8{
    "add",    "union",          "cut",            "sub",      "diff",   "intersect", "bevel",
    "shell",  "extrude",        "inset",          "subsurf",  "subdiv", "move",      "translate",
    "rot",    "rotate",         "scale",          "align_z0", "align",  "on",        "place_on",
    "mirror", "pattern_linear", "pattern_radial", "array",    "radial", "mat",       "material",
    "color",
};

const unsupported_prims = [_][]const u8{
    "revolve", "arc_tube", "tube",   "extrude2d", "loft", "thread", "helix", "sweep", "text3d",
    "text",    "load",     "import",
};

fn member(list: []const []const u8, name: []const u8) bool {
    for (list) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

/// 求值 `name(args)`。`args` 仍归调用方所有。
pub fn eval(ev: *Evaluator, name: []const u8, args: *Args, ln: usize) Error!Value {
    const text = try std.fmt.allocPrint(ev.gpa, "line {d}: {s}()", .{ ln, name });
    defer ev.gpa.free(text);
    const ctx: Ctx = .{ .gpa = ev.gpa, .diag = ev.diag, .text = text };
    if (kwargs.call(name)) |allowed| try kwargs.check(args, allowed, ctx);
    const eq = std.mem.eql;

    const math_fns = .{
        .{ "sqrt", true },
        .{ "sin", true },
        .{ "cos", true },
        .{ "asin", true },
        .{ "acos", true },
        .{ "abs", false },
        .{ "deg", false },
        .{ "rad", false },
    };
    inline for (math_fns) |mf| if (eq(u8, name, mf[0])) {
        const x = try args.num(ctx, 0, &.{"x"}, null);
        const r = mathFn(mf[0], x);
        if (!mf[1]) return .{ .num = r };
        const plain: Ctx = .{ .gpa = ev.gpa, .diag = ev.diag, .text = mf[0] };
        return .{ .num = try Evaluator.finite(plain, r) };
    };

    if (member(&.{ "bezier", "nurbs", "bspline", "clearance", "section" }, name))
        return ctx.fail(error.Unsupported, "not available yet in this build", .{});

    if (eq(u8, name, "checkpoint") or eq(u8, name, "rollback")) {
        const tag = try ctx.str(args.posAt(0) orelse args.anyKw(&.{ "name", "tag" }) orelse
            return ctx.fail(error.Argument, "missing tag", .{}));
        if (eq(u8, name, "checkpoint")) {
            try ev.scene.checkpoint(ev.gpa, tag);
        } else {
            ev.scene.rollback(ev.gpa, tag, ev.diag) catch |e| return prefixed(ctx, e);
        }
        return .{ .boolean = true };
    }
    if (eq(u8, name, "undo")) {
        ev.scene.undo(ev.gpa, ev.diag) catch |e| return prefixed(ctx, e);
        return .{ .boolean = true };
    }
    if (eq(u8, name, "del") or eq(u8, name, "remove")) {
        const target = try ctx.str(args.posAt(0) orelse args.kwarg("name") orelse
            return ctx.fail(error.Argument, "missing part name", .{}));
        ev.scene.removePart(ev.gpa, target, ev.diag) catch |e| return prefixed(ctx, e);
        return .{ .boolean = true };
    }

    if (member(&pipe_forms, name)) {
        if (args.pos.items.len == 0) return ctx.fail(
            error.Argument,
            "requires target mesh as first argument (or use `mesh | {s}(...)`)",
            .{name},
        );
        var base = args.pos.orderedRemove(0);
        errdefer base.deinit(ev.gpa);
        if (base != .mesh) return ctx.fail(error.TypeMismatch, "expected mesh", .{});
        try pipe_ops.apply(ev, &base.mesh, name, args, ln);
        return base;
    }

    const op_id = ev.scene.nextOp();
    if (member(&unsupported_prims, name))
        return ctx.fail(error.Unsupported, "not available yet in this build", .{});
    var mesh = try primitive(ev, name, args, ctx, op_id) orelse
        return ctx.fail(error.Unknown, "unknown function '{s}'", .{name});
    errdefer mesh.deinit(ev.gpa);
    try place(ev, &mesh, name, args, ctx);
    return .{ .mesh = mesh };
}

fn mathFn(comptime name: []const u8, x: f64) f64 {
    return switch (name[0]) {
        's' => if (name.len == 4) @sqrt(x) else @sin(x),
        'c' => @cos(x),
        'a' => switch (name[1]) {
            'b' => @abs(x),
            's' => std.math.asin(x),
            else => std.math.acos(x),
        },
        'd' => x * (180.0 / std.math.pi),
        'r' => x * (std.math.pi / 180.0),
        else => unreachable, // 只用于上面列出的名字
    };
}

/// 场景错误的说明前加调用上下文，如 `line 1: undo(): nothing to undo`。
fn prefixed(ctx: Ctx, e: Error) Error {
    try ctx.diag.prefix(ctx.gpa, ctx.text);
    return e;
}

fn warnClamped(
    ev: *Evaluator,
    op: []const u8,
    param: []const u8,
    req: usize,
    lo: usize,
    hi: usize,
) Error!void {
    if (req >= lo and req <= hi) return;
    const fmt = "{s}: {s}={d} clamped to {d} (supported range {d}..={d})";
    const text = try std.fmt.allocPrint(ev.gpa, fmt, .{
        op, param, req, std.math.clamp(req, lo, hi), lo, hi,
    });
    defer ev.gpa.free(text);
    try ev.scene.addWarning(ev.gpa, text);
}

fn segs(
    ev: *Evaluator,
    args: *const Args,
    ctx: Ctx,
    idx: usize,
    op: []const u8,
    lo: usize,
    hi: usize,
) Error!usize {
    const n = value.toCount(try args.num(ctx, idx, &.{ "segs", "segments", "sides" }, 32));
    try warnClamped(ev, op, "segs", n, lo, hi);
    return n;
}

fn positive(v: f64) bool {
    return std.math.isFinite(v) and v > 1e-9;
}

/// 按轴名把 Z 向的柱体转到 X 或 Y 方向；不是字符串或不是 x / y 时不动。
fn orient(mesh: *Mesh, axis: ?*const Value) void {
    const v = axis orelse return;
    if (v.* != .str) return;
    if (std.ascii.eqlIgnoreCase(v.str, "x")) mesh.rotateDeg(0, 90, 0);
    if (std.ascii.eqlIgnoreCase(v.str, "y")) mesh.rotateDeg(90, 0, 0);
}

fn primitive(ev: *Evaluator, name: []const u8, args: *const Args, ctx: Ctx, op: u32) Error!?Mesh {
    const eq = std.mem.eql;
    const gpa = ev.gpa;
    if (eq(u8, name, "box")) {
        const sx = try args.num(ctx, 0, &.{ "sx", "x", "w", "width" }, null);
        const sy = try args.num(ctx, 1, &.{ "sy", "y", "d", "depth" }, sx);
        const sz = try args.num(ctx, 2, &.{ "sz", "z", "h", "height" }, sy);
        if (!positive(sx) or !positive(sy) or !positive(sz)) return ctx.fail(
            error.InvalidValue,
            "box requires positive dimensions (sx={f}, sy={f}, sz={f})",
            .{ d(sx), d(sy), d(sz) },
        );
        return try prim.box(gpa, sx, sy, sz, op);
    }
    if (eq(u8, name, "cyl") or eq(u8, name, "cylinder") or eq(u8, name, "prism")) {
        const r = try args.num(ctx, 0, &.{ "r", "radius" }, null);
        const h = try args.num(ctx, 1, &.{ "h", "height", "len", "length" }, null);
        if (!positive(r) or !positive(h)) return ctx.fail(
            error.InvalidValue,
            "cyl requires positive radius and height (r={f}, h={f})",
            .{ d(r), d(h) },
        );
        var m = try prim.cylinder(gpa, r, h, try segs(ev, args, ctx, 2, "cyl", 3, 128), op);
        orient(&m, args.kwarg("axis") orelse args.posAt(3));
        return m;
    }
    if (eq(u8, name, "cone") or eq(u8, name, "frustum")) {
        const r0 = try args.num(ctx, 0, &.{ "r0", "r_bot", "r_bottom" }, null);
        const r1 = try args.num(ctx, 1, &.{ "r1", "r_top" }, null);
        const h = try args.num(ctx, 2, &.{ "h", "height" }, null);
        if (!positive(h) or !std.math.isFinite(r0) or !std.math.isFinite(r1) or r0 < 0 or r1 < 0 or
            @max(r0, r1) <= 1e-9) return ctx.fail(
            error.InvalidValue,
            "cone requires positive height and at least one positive radius " ++
                "(r0={f}, r1={f}, h={f})",
            .{ d(r0), d(r1), d(h) },
        );
        const s = value.toCount(try args.num(ctx, 3, &.{ "segs", "segments" }, 32));
        try warnClamped(ev, "cone", "segs", s, 3, 128);
        var m = try prim.cone(gpa, r0, r1, h, s, op);
        orient(&m, args.kwarg("axis"));
        return m;
    }
    if (eq(u8, name, "sphere")) {
        const r = try args.num(ctx, 0, &.{ "r", "radius" }, null);
        if (!positive(r)) return ctx.fail(
            error.InvalidValue,
            "sphere requires positive radius (r={f})",
            .{d(r)},
        );
        const s = value.toCount(try args.num(ctx, 1, &.{ "segs", "segments" }, 32));
        try warnClamped(ev, "sphere", "segs", s, 4, 96);
        return try prim.sphere(gpa, r, s, @max(s / 2, 12), op);
    }
    if (eq(u8, name, "torus")) {
        const big = try args.num(ctx, 0, &.{ "R", "major" }, null);
        const small = try args.num(ctx, 1, &.{ "r", "minor" }, null);
        if (!positive(big) or !positive(small)) return ctx.fail(
            error.InvalidValue,
            "torus requires positive major and minor radii (R={f}, r={f})",
            .{ d(big), d(small) },
        );
        const s = value.toCount(try args.num(ctx, 2, &.{ "segs", "segments" }, 32));
        try warnClamped(ev, "torus", "segs", s, 6, 96);
        return try prim.torus(gpa, big, small, s, @max(s / 2, 12), op);
    }
    if (eq(u8, name, "pipe") or eq(u8, name, "hollow_cyl")) {
        const ro = try args.num(ctx, 0, &.{ "r_out", "ro", "outer", "r" }, null);
        const ri = try args.num(ctx, 1, &.{ "r_in", "ri", "inner" }, null);
        const h = try args.num(ctx, 2, &.{ "h", "height", "len", "length" }, null);
        const s = value.toCount(try args.num(ctx, 3, &.{ "segs", "segments" }, 32));
        try warnClamped(ev, "pipe", "segs", s, 6, 128);
        if (ro <= 1e-6 or ri <= 1e-6 or ri >= ro - 1e-6) return ctx.fail(
            error.InvalidValue,
            "pipe requires 0 < r_in ({f}) < r_out ({f})",
            .{ d(ri), d(ro) },
        );
        if (h <= 1e-6) return ctx.fail(error.InvalidValue, "pipe height must be positive", .{});
        var m = try prim.pipe(gpa, ro, ri, h, s, op);
        orient(&m, args.kwarg("axis") orelse args.posAt(4));
        return m;
    }
    return null;
}

fn d(v: f64) forma_mesh.decimal.Display {
    return forma_mesh.decimal.display(v);
}

/// 基本体共用的 `rot=`、`at=`（一个或多个点）、`z0=`。
fn place(ev: *Evaluator, mesh: *Mesh, name: []const u8, args: *const Args, ctx: Ctx) Error!void {
    const gpa = ev.gpa;
    if (args.anyKw(&.{ "rot", "rotate" })) |r| {
        const v = try ctx.vec3(r);
        mesh.rotateDeg(v.x, v.y, v.z);
    }
    if (!std.mem.eql(u8, name, "arc_tube")) if (args.anyKw(&.{ "at", "center" })) |at| {
        const pts = try ctx.vec3List(at);
        defer gpa.free(pts);
        if (pts.len > max_batch_points) return ctx.fail(
            error.LimitExceeded,
            "at=[...] count {d} exceeds limit ({d})",
            .{ pts.len, max_batch_points },
        );
        if (pts.len == 1) {
            mesh.translate(pts[0]);
        } else if (pts.len > 1) {
            try batch(gpa, mesh, pts, ctx);
        }
    };
    if (args.kwarg("z0")) |z| {
        const z0 = try ctx.num(z);
        const bb = mesh.aabb();
        if (bb.isValid()) mesh.translate(.init(0, 0, z0 - bb.min.z));
    }
}

/// 在每个点放一份副本。副本互不相交时直接合并；相交时需要布尔并集。
fn batch(gpa: std.mem.Allocator, mesh: *Mesh, pts: []const Vec3, ctx: Ctx) Error!void {
    var combined: Mesh = .empty;
    errdefer combined.deinit(gpa);
    for (pts) |p| {
        var inst = try mesh.clone(gpa);
        defer inst.deinit(gpa);
        inst.translate(p);
        if (combined.faces.items.len > 0 and combined.aabb().overlaps(inst.aabb(), 1e-5))
            return ctx.fail(
                error.Unsupported,
                "overlapping at=[...] instances need a boolean union, " ++
                    "not available yet in this build",
                .{},
            );
        try combined.appendMesh(gpa, &inst);
    }
    mesh.deinit(gpa);
    mesh.* = combined;
}
