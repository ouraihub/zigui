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
    "color",  "decimate",       "lod",            "smooth",   "flat",   "solidify",  "deform",
    "unwrap", "uv",             "remesh",         "bisect",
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

    if (try query(ev, name, args, ctx)) |result| return result;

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
    if (try @import("profile_calls.zig").apply(ev, name, args, ctx, op_id)) |v| {
        var result = v;
        errdefer result.deinit(ev.gpa);
        if (result == .mesh) try place(ev, &result.mesh, name, args, ctx);
        return result;
    }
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
    if (eq(u8, name, "thread") or eq(u8, name, "helix")) {
        const r0 = try args.num(ctx, 0, &.{ "r_minor", "r_min", "r_in", "r" }, null);
        const r1 = try args.num(ctx, 1, &.{ "r_major", "r_maj", "r_out" }, r0 * 1.15);
        const pitch = try args.num(ctx, 2, &.{ "pitch", "p" }, r0 * 0.3);
        const turns = try args.num(ctx, 3, &.{ "turns", "n" }, 4);
        const n = value.toCount(try args.num(ctx, 4, &.{ "segs", "segments" }, 28));
        try warnClamped(ev, "thread", "segs", n, 12, 96);
        return forma_modeling.thread.make(gpa, r0, r1, pitch, turns, n, op) catch |e| return featureError(ctx, e);
    }
    if (eq(u8, name, "loft")) return try loft(ev, args, ctx, op);
    if (eq(u8, name, "load") or eq(u8, name, "import")) {
        const arg = args.anyKw(&.{ "path", "file" }) orelse args.posAt(0) orelse
            return ctx.fail(error.Argument, "missing asset path", .{});
        const path = try ctx.str(arg);
        const yup = if (args.kwarg("yup")) |v| try ctx.boolean(v) else null;
        const loader = ev.loader orelse return ctx.fail(error.Unsupported, "this host does not supply mesh assets", .{});
        return loader.load(loader.context, gpa, path, yup, op) catch |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            return ctx.fail(error.ImportFailed, "could not import '{s}': {s}", .{ path, @errorName(e) });
        };
    }
    return null;
}

fn featureError(ctx: Ctx, e: anyerror) Error {
    if (e == error.OutOfMemory) return error.OutOfMemory;
    return ctx.fail(error.InvalidValue, "{s}", .{@errorName(e)});
}

fn loft(ev: *Evaluator, args: *const Args, ctx: Ctx, op: u32) Error!Mesh {
    const raw = args.anyKw(&.{ "sections", "profiles" }) orelse args.posAt(0) orelse
        return ctx.fail(error.Argument, "missing sections", .{});
    if (raw.* != .list) return ctx.fail(error.TypeMismatch, "expected a list of (z, [(x,y), ...])", .{});
    if (raw.list.len > 256) return ctx.fail(error.LimitExceeded, "at most 256 loft sections", .{});
    var scratch = std.heap.ArenaAllocator.init(ev.gpa);
    defer scratch.deinit();
    const mem = scratch.allocator();
    const sections = try mem.alloc(forma_modeling.loft.Section, raw.list.len);
    for (raw.list, sections) |*item, *section| {
        if (item.* != .list or item.list.len != 2 or item.list[1] != .list)
            return ctx.fail(error.TypeMismatch, "each section must be (z, [(x,y), ...])", .{});
        const z = try ctx.num(&item.list[0]);
        const profile = item.list[1].list;
        if (profile.len > 1024) return ctx.fail(error.LimitExceeded, "at most 1024 points per profile", .{});
        const points = try mem.alloc([2]f64, profile.len);
        for (profile, points) |*p, *xy| {
            if (p.* != .list or p.list.len != 2) return ctx.fail(error.TypeMismatch, "expected (x,y)", .{});
            xy.* = .{ try ctx.num(&p.list[0]), try ctx.num(&p.list[1]) };
        }
        section.* = .{ .z = z, .points = points };
    }
    const n = value.toCount(try args.num(ctx, 1, &.{ "segs", "segments" }, 24));
    try warnClamped(ev, "loft", "segs", n, 8, 128);
    return forma_modeling.loft.make(ev.gpa, sections, n, op) catch |e| return featureError(ctx, e);
}

fn query(ev: *Evaluator, name: []const u8, args: *const Args, ctx: Ctx) Error!?Value {
    const gpa = ev.gpa;
    const spatial = forma_mesh.spatial;
    const fixed = forma_mesh.decimal.fixed;
    if (std.mem.eql(u8, name, "section")) {
        const part = try ctx.mesh(args.posAt(0) orelse args.kwarg("part") orelse
            return ctx.fail(error.Argument, "missing part", .{}));
        const z = try args.num(ctx, 1, &.{"z"}, 0);
        const r = spatial.section(gpa, part, z) catch |e| return featureError(ctx, e);
        const msg = try std.fmt.allocPrint(gpa, "section(part, z={f}): loops={d} area={f} perim={f} xy=[{f},{f}]..[{f},{f}] size=[{f},{f}]", .{
            fixed(z, 3),                   r.loops,                       fixed(r.area, 4),   fixed(r.perimeter, 4),
            fixed(r.min[0], 3),            fixed(r.min[1], 3),            fixed(r.max[0], 3), fixed(r.max[1], 3),
            fixed(r.max[0] - r.min[0], 3), fixed(r.max[1] - r.min[1], 3),
        });
        defer gpa.free(msg);
        try ev.scene.addNote(gpa, msg);
        return .{ .num = r.area };
    }
    if (std.mem.eql(u8, name, "clearance")) {
        const a = try ctx.mesh(args.posAt(0) orelse args.kwarg("a") orelse
            return ctx.fail(error.Argument, "missing part a", .{}));
        const b = try ctx.mesh(args.posAt(1) orelse args.kwarg("b") orelse
            return ctx.fail(error.Argument, "missing part b", .{}));
        const r = spatial.clearance(gpa, a, b) catch |e| return featureError(ctx, e);
        const msg = if (r.aabb_gap) |gap|
            try std.fmt.allocPrint(gpa, "clearance(a, b): INTERSECTING min_dist={f} aabb_gap=[{f},{f},{f}]", .{
                fixed(r.distance, 4), fixed(gap.x, 3), fixed(gap.y, 3), fixed(gap.z, 3),
            })
        else if (r.closest_a) |pa| blk: {
            const pb = r.closest_b.?;
            break :blk try std.fmt.allocPrint(gpa, "clearance(a, b): CLEAR min_dist={f} closest_a=[{f},{f},{f}] closest_b=[{f},{f},{f}]", .{
                fixed(r.distance, 4), fixed(pa.x, 3), fixed(pa.y, 3), fixed(pa.z, 3),
                fixed(pb.x, 3),       fixed(pb.y, 3), fixed(pb.z, 3),
            });
        } else try std.fmt.allocPrint(gpa, "clearance(a, b): CLEAR min_dist={f}", .{fixed(r.distance, 4)});
        defer gpa.free(msg);
        try ev.scene.addNote(gpa, msg);
        return .{ .num = r.distance };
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
            try batch(gpa, mesh, pts, ctx, ev.scene.nextOp());
        }
    };
    if (!std.mem.eql(u8, name, "extrude2d")) if (args.kwarg("z0")) |z| {
        const z0 = try ctx.num(z);
        const bb = mesh.aabb();
        if (bb.isValid()) mesh.translate(.init(0, 0, z0 - bb.min.z));
    };
}

/// 在每个点放一份副本。副本互不相交时直接合并；相交时需要布尔并集。
fn batch(gpa: std.mem.Allocator, mesh: *Mesh, pts: []const Vec3, ctx: Ctx, op_id: u32) Error!void {
    var combined: Mesh = .empty;
    errdefer combined.deinit(gpa);
    var inst = try mesh.clone(gpa);
    defer inst.deinit(gpa);
    for (pts) |p| {
        if (!p.isFinite()) return ctx.fail(error.InvalidValue, "invalid placement", .{});
        @memcpy(inst.verts.items, mesh.verts.items);
        inst.translate(p);
        if (combined.faces.items.len > 0 and combined.aabb().overlaps(inst.aabb(), 0)) {
            const next = forma_modeling.boolean.apply(gpa, &combined, &inst, .add, op_id) catch |err|
                {
                    if (err == error.OutOfMemory) return err;
                    return ctx.fail(err, "{s}", .{@errorName(err)});
                };
            combined.deinit(gpa);
            combined = next;
        } else {
            if (inst.faces.items.len > 200_000 - @min(combined.faces.items.len, 200_000))
                return ctx.fail(error.LimitExceeded, "combined placement exceeds face limit", .{});
            try combined.appendMesh(gpa, &inst);
        }
    }
    mesh.deinit(gpa);
    mesh.* = combined;
}
