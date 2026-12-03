//! 管道操作 `mesh | name(...)`：平移、旋转、缩放、对齐、放置和材质。原地修改网格。

const std = @import("std");
const forma_mesh = @import("zigui_forma_mesh");
const forma_modeling = @import("zigui_forma_modeling");
const Evaluator = @import("Evaluator.zig");
const value = @import("value.zig");
const kwargs = @import("kwargs.zig");

const Mesh = forma_mesh.Mesh;
const Vec3 = forma_mesh.Vec3;
const decimal = forma_mesh.decimal;
const placement = forma_modeling.placement;
const Args = value.Args;
const Ctx = value.Ctx;
const Error = value.Error;

/// 已知但还没有移植的操作。
const unsupported = [_][]const u8{
    "add",      "union",          "cut",    "sub",      "diff",   "intersect", "bevel",
    "shell",    "extrude",        "inset",  "subsurf",  "subdiv", "mirror",    "pattern_linear",
    "array",    "pattern_radial", "radial", "decimate", "lod",    "smooth",    "flat",
    "solidify", "deform",         "unwrap", "uv",       "remesh", "bisect",
};

pub fn apply(
    ev: *Evaluator,
    mesh: *Mesh,
    name: []const u8,
    args: *const Args,
    ln: usize,
) Error!void {
    const gpa = ev.gpa;
    const text = try std.fmt.allocPrint(gpa, "line {d}: | {s}()", .{ ln, name });
    defer gpa.free(text);
    const ctx: Ctx = .{ .gpa = gpa, .diag = ev.diag, .text = text };
    if (kwargs.pipe(name)) |allowed| try kwargs.check(args, allowed, ctx);
    _ = ev.scene.nextOp();
    const eq = std.mem.eql;
    const pos = args.pos.items;

    if (eq(u8, name, "move") or eq(u8, name, "translate")) {
        const v = if (pos.len == 1) try ctx.vec3(&pos[0]) else Vec3.init(
            try optNum(ctx, args, 0, 0),
            try optNum(ctx, args, 1, 0),
            try optNum(ctx, args, 2, 0),
        );
        mesh.translate(v);
    } else if (eq(u8, name, "rot") or eq(u8, name, "rotate")) {
        mesh.rotateDeg(
            try optNum(ctx, args, 0, 0),
            try optNum(ctx, args, 1, 0),
            try optNum(ctx, args, 2, 0),
        );
    } else if (eq(u8, name, "scale")) {
        const x = args.posAt(0) orelse return ctx.fail(error.Argument, "missing scale", .{});
        const sx = try ctx.num(x);
        const sy = try optNum(ctx, args, 1, sx);
        const sz = try optNum(ctx, args, 2, sy);
        const bad = struct {
            fn f(v: f64) bool {
                return !std.math.isFinite(v) or @abs(v) <= 1e-9;
            }
        }.f;
        if (bad(sx) or bad(sy) or bad(sz)) return ctx.fail(
            error.InvalidValue,
            "scale requires non-zero finite axes (sx={f}, sy={f}, sz={f})",
            .{ decimal.display(sx), decimal.display(sy), decimal.display(sz) },
        );
        mesh.scaleBy(.init(sx, sy, sz));
    } else if (eq(u8, name, "align_z0")) {
        const z = try optNum(ctx, args, 0, 0);
        placement.alignTo(mesh, .z, .min, z);
    } else if (eq(u8, name, "align")) {
        try alignOp(mesh, args, ctx);
    } else if (eq(u8, name, "on") or eq(u8, name, "place_on")) {
        const base = try ctx.mesh(args.posAt(0) orelse args.kwarg("base") orelse
            return ctx.fail(error.Argument, "missing base part", .{}));
        const gap = if (args.kwarg("gap") orelse args.posAt(1)) |v| try ctx.num(v) else 0;
        placement.placeOn(mesh, base, gap);
    } else if (eq(u8, name, "mat") or eq(u8, name, "material")) {
        try matOp(gpa, mesh, args, ctx);
    } else if (eq(u8, name, "color")) {
        try colorOp(gpa, mesh, args, ctx);
    } else if (member(&unsupported, name)) {
        return ctx.fail(error.Unsupported, "not available yet in this build", .{});
    } else {
        return ctx.fail(error.Unknown, "unknown pipeline op '{s}'", .{name});
    }
}

fn member(list: []const []const u8, name: []const u8) bool {
    for (list) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

fn optNum(ctx: Ctx, args: *const Args, i: usize, def: f64) Error!f64 {
    return if (args.posAt(i)) |v| ctx.num(v) else def;
}

/// 字符串的第一个字符（UTF-8 编码），空串时为 `fallback`。
fn firstChar(s: []const u8, fallback: []const u8) []const u8 {
    if (s.len == 0) return fallback;
    const n = std.unicode.utf8ByteSequenceLength(s[0]) catch 1;
    return s[0..@min(s.len, n)];
}

fn alignOp(mesh: *Mesh, args: *const Args, ctx: Ctx) Error!void {
    const axis_s = try ctx.str(args.kwarg("axis") orelse args.posAt(0) orelse
        return ctx.fail(error.Argument, "missing axis", .{}));
    const mode = if (args.kwarg("mode") orelse args.posAt(1)) |v| try ctx.str(v) else "min";
    const target_arg = args.anyKw(&.{ "val", "to" }) orelse args.posAt(2);
    const target = if (target_arg) |v| try ctx.num(v) else 0;
    if (!mesh.aabb().isValid()) return;
    const ch = firstChar(axis_s, "z");
    const axis: placement.Axis = if (ch.len == 1) switch (std.ascii.toLower(ch[0])) {
        'x' => .x,
        'y' => .y,
        'z' => .z,
        else => return ctx.fail(error.InvalidValue, "invalid align axis '{s}' (use x, y, z)", .{
            ch,
        }),
    } else return ctx.fail(error.InvalidValue, "invalid align axis '{s}' (use x, y, z)", .{ch});
    // 模式名按 ASCII 忽略大小写比较；参照引擎按 Unicode 转小写，只有个别非 ASCII 字符会不同。
    const anchor = anchorOf(mode) orelse
        return ctx.fail(error.InvalidValue, "invalid align mode '{s}' (use min, center, max)", .{
            mode,
        });
    placement.alignTo(mesh, axis, anchor, target);
}

fn anchorOf(mode: []const u8) ?placement.Anchor {
    const groups = .{
        .{ placement.Anchor.min, [_][]const u8{ "min", "bottom", "left", "front", "lo" } },
        .{ placement.Anchor.max, [_][]const u8{ "max", "top", "right", "back", "hi" } },
        .{ placement.Anchor.center, [_][]const u8{ "center", "mid", "middle" } },
    };
    inline for (groups) |g| for (g[1]) |n| if (std.ascii.eqlIgnoreCase(n, mode)) return g[0];
    return null;
}

fn toF32Unit(v: f64) f32 {
    return std.math.clamp(@as(f32, @floatCast(v)), 0, 1);
}

fn matOp(gpa: std.mem.Allocator, mesh: *Mesh, args: *const Args, ctx: Ctx) Error!void {
    const name = if (args.kwarg("name") orelse args.posAt(0)) |v| try ctx.str(v) else "mat";
    const col_arg = args.kwarg("color") orelse args.posAt(1);
    const col = if (col_arg) |v| try ctx.vec3(v) else Vec3.init(0.78, 0.80, 0.84);
    const metallic = try args.num(ctx, 2, &.{ "metallic", "m" }, 0.1);
    const rough = try args.num(ctx, 3, &.{ "roughness", "r" }, 0.5);
    const tag = if (args.anyKw(&.{ "faces", "tag" })) |v| try ctx.str(v) else null;
    try mesh.assignMaterial(gpa, .{
        .name = name,
        .color = .{ @floatCast(col.x), @floatCast(col.y), @floatCast(col.z), 1 },
        .metallic = toF32Unit(metallic),
        .roughness = toF32Unit(rough),
    }, tag);
}

fn colorOp(gpa: std.mem.Allocator, mesh: *Mesh, args: *const Args, ctx: Ctx) Error!void {
    const pos = args.pos.items;
    const col = if (pos.len == 1) try ctx.vec3(&pos[0]) else Vec3.init(
        try ctx.num(args.posAt(0) orelse return ctx.fail(error.Argument, "missing r", .{})),
        try ctx.num(args.posAt(1) orelse return ctx.fail(error.Argument, "missing g", .{})),
        try ctx.num(args.posAt(2) orelse return ctx.fail(error.Argument, "missing b", .{})),
    );
    const name = try std.fmt.allocPrint(gpa, "rgb_{f}_{f}_{f}", .{
        decimal.fixed(col.x, 2), decimal.fixed(col.y, 2), decimal.fixed(col.z, 2),
    });
    defer gpa.free(name);
    try mesh.assignMaterial(gpa, .{
        .name = name,
        .color = .{ @floatCast(col.x), @floatCast(col.y), @floatCast(col.z), 1 },
        .metallic = 0.1,
        .roughness = 0.5,
    }, null);
}
