//! 每个函数和管道操作接受的关键字参数，以及拼错时的提示。表与参照引擎相同。

const std = @import("std");
const Value = @import("value.zig");

const L = []const []const u8;

/// 把字符串元组变成静态切片。
fn strs(comptime items: anytype) L {
    const out = comptime blk: {
        var arr: [items.len][]const u8 = undefined;
        for (items, 0..) |s, i| arr[i] = s;
        break :blk arr;
    };
    return &out;
}

/// 基本体共用的放置关键字接在各自列表之后。
fn withPlace(comptime own: anytype) L {
    return strs(own ++ .{ "rot", "rotate", "at", "center", "z0" });
}

/// 函数调用 `name(...)` 接受的关键字；不在表里的名字不检查。
pub fn call(name: []const u8) ?L {
    const eq = std.mem.eql;
    const t = struct {
        const math: L = strs(.{"x"});
        const bezier: L = strs(.{ "points", "pts", "segs", "segments" });
        const nurbs: L = strs(.{ "points", "pts", "degree", "deg", "segs", "segments", "weights" });
        const clearance: L = strs(.{ "a", "b" });
        const section: L = strs(.{ "part", "z" });
        const tagged: L = strs(.{ "name", "tag" });
        const none: L = strs(.{});
        const box = withPlace(.{
            "sx", "x", "w", "width",  "sy", "y", "d", "depth",
            "sz", "z", "h", "height",
        });
        const cyl = withPlace(.{
            "r", "radius", "h", "height", "len", "length", "segs", "segments", "sides", "axis",
        });
        const cone = withPlace(.{
            "r0", "r_bot", "r_bottom", "r1", "r_top", "h", "height", "segs", "segments", "axis",
        });
        const sphere = withPlace(.{ "r", "radius", "segs", "segments" });
        const torus = withPlace(.{ "R", "major", "r", "minor", "segs", "segments" });
        const revolve = withPlace(.{ "profile", "points", "pts", "segs", "segments" });
        const arc_tube: L = strs(.{
            "center", "at",      "rx", "r_x", "rz",     "r_z",    "start", "start_deg", "a0",
            "end",    "end_deg", "a1", "r",   "tube_r", "radius", "segs",  "segments",  "arc_segs",
            "rot",    "rotate",  "z0",
        });
        const tube = withPlace(.{ "points", "pts", "r", "radius", "segs", "segments", "closed" });
        const extrude2d: L = strs(.{
            "points", "pts", "z0", "z1", "holes", "rot", "rotate", "at", "center",
        });
        const pipe = withPlace(.{
            "r_out", "ro",     "outer", "r",        "r_in", "ri", "inner", "h", "height",
            "len",   "length", "segs",  "segments", "axis",
        });
        const loft = withPlace(.{ "sections", "profiles", "segs", "segments" });
        const thread = withPlace(.{
            "r_minor", "r_min", "r_in", "r",    "r_major",  "r_maj", "r_out", "pitch",
            "p",       "turns", "n",    "segs", "segments",
        });
        const sweep = withPlace(.{
            "profile", "path", "closed", "scale_end", "taper", "twist", "twist_deg",
        });
        const text3d = withPlace(.{ "text", "size", "h", "height", "depth", "d", "t" });
        const load = withPlace(.{ "path", "file", "yup" });
    };
    const groups = .{
        .{ &[_][]const u8{ "sqrt", "sin", "cos", "asin", "acos", "abs", "deg", "rad" }, t.math },
        .{ &[_][]const u8{"bezier"}, t.bezier },
        .{ &[_][]const u8{ "nurbs", "bspline" }, t.nurbs },
        .{ &[_][]const u8{"clearance"}, t.clearance },
        .{ &[_][]const u8{"section"}, t.section },
        .{ &[_][]const u8{ "checkpoint", "rollback", "del", "remove" }, t.tagged },
        .{ &[_][]const u8{"undo"}, t.none },
        .{ &[_][]const u8{"box"}, t.box },
        .{ &[_][]const u8{ "cyl", "cylinder", "prism" }, t.cyl },
        .{ &[_][]const u8{ "cone", "frustum" }, t.cone },
        .{ &[_][]const u8{"sphere"}, t.sphere },
        .{ &[_][]const u8{"torus"}, t.torus },
        .{ &[_][]const u8{"revolve"}, t.revolve },
        .{ &[_][]const u8{"arc_tube"}, t.arc_tube },
        .{ &[_][]const u8{"tube"}, t.tube },
        .{ &[_][]const u8{"extrude2d"}, t.extrude2d },
        .{ &[_][]const u8{ "pipe", "hollow_cyl" }, t.pipe },
        .{ &[_][]const u8{"loft"}, t.loft },
        .{ &[_][]const u8{ "thread", "helix" }, t.thread },
        .{ &[_][]const u8{"sweep"}, t.sweep },
        .{ &[_][]const u8{ "text3d", "text" }, t.text3d },
        .{ &[_][]const u8{ "load", "import" }, t.load },
    };
    inline for (groups) |g| for (g[0]) |n| if (eq(u8, n, name)) return g[1];
    return null;
}

/// 管道操作 `| name(...)` 接受的关键字；不在表里的名字不检查。
pub fn pipe(name: []const u8) ?L {
    const eq = std.mem.eql;
    const groups = .{
        .{ strs(.{ "add", "union", "cut", "sub", "diff", "intersect" }), strs(.{ "other", "at" }) },
        .{ strs(.{"bevel"}), strs(.{ "edges", "w", "width", "r", "radius", "segs", "segments" }) },
        .{ &[_][]const u8{"shell"}, &[_][]const u8{ "t", "thickness", "wall", "open_top" } },
        .{ &[_][]const u8{"extrude"}, &[_][]const u8{ "faces", "dist", "d" } },
        .{ &[_][]const u8{"inset"}, &[_][]const u8{ "faces", "amt", "amount", "depth" } },
        .{ strs(.{ "subsurf", "subdiv" }), strs(.{ "levels", "level", "n", "crease" }) },
        .{
            strs(.{ "move", "translate", "rot", "rotate", "scale", "align_z0", "color", "flat" }),
            strs(.{}),
        },
        .{ &[_][]const u8{"align"}, &[_][]const u8{ "axis", "mode", "val", "to" } },
        .{ &[_][]const u8{ "on", "place_on" }, &[_][]const u8{ "base", "gap" } },
        .{
            strs(.{ "mat", "material" }),
            strs(.{ "name", "color", "metallic", "m", "roughness", "r", "faces", "tag" }),
        },
        .{ &[_][]const u8{"mirror"}, &[_][]const u8{ "axis", "union" } },
        .{ strs(.{ "pattern_linear", "array" }), strs(.{ "count", "n", "step", "union" }) },
        .{
            strs(.{ "pattern_radial", "radial" }),
            strs(.{ "count", "n", "r", "radius", "axis", "union" }),
        },
        .{ strs(.{ "decimate", "lod" }), strs(.{ "ratio", "faces", "target_faces" }) },
        .{ &[_][]const u8{"smooth"}, &[_][]const u8{ "angle", "weighted" } },
        .{ &[_][]const u8{"solidify"}, &[_][]const u8{ "t", "thickness", "offset", "open_top" } },
        .{
            strs(.{"deform"}),
            strs(.{ "mode", "axis", "path", "corners", "angle", "factor", "subdivs" }),
        },
        .{ &[_][]const u8{ "unwrap", "uv" }, &[_][]const u8{ "angle", "margin" } },
        .{ &[_][]const u8{"remesh"}, &[_][]const u8{ "voxel_size", "size" } },
        .{ &[_][]const u8{"bisect"}, &[_][]const u8{ "normal", "offset", "clear_inner", "cap" } },
    };
    inline for (groups) |g| for (g[0]) |n| if (eq(u8, n, name)) return g[1];
    return null;
}

/// 检查关键字参数都在 `allowed` 里。不在时报字节序最小的那个未知名字，距离不超过 2 时给出建议。
pub fn check(args: *const Value.Args, allowed: L, ctx: Value.Ctx) Value.Error!void {
    var first: ?[]const u8 = null;
    for (args.kw.items) |k| {
        if (contains(allowed, k.name)) continue;
        if (first == null or std.mem.order(u8, k.name, first.?) == .lt) first = k.name;
    }
    const bad = first orelse return;
    if (allowed.len == 0) return ctx.fail(
        error.Argument,
        "unknown keyword argument '{s}' (accepts positional arguments only)",
        .{bad},
    );
    var best: ?[]const u8 = null;
    var best_d: usize = 3;
    for (allowed) |cand| {
        const d = editDistance(bad, cand);
        if (d < best_d) {
            best_d = d;
            best = cand;
        }
    }
    var list: std.Io.Writer.Allocating = .init(ctx.gpa);
    defer list.deinit();
    for (allowed, 0..) |a, i| {
        if (i > 0) list.writer.writeAll(", ") catch return error.OutOfMemory;
        list.writer.writeAll(a) catch return error.OutOfMemory;
    }
    if (best) |b| return ctx.fail(
        error.Argument,
        "unknown keyword argument '{s}' — did you mean '{s}'? (valid: {s})",
        .{ bad, b, list.written() },
    );
    return ctx.fail(error.Argument, "unknown keyword argument '{s}' (valid: {s})", .{
        bad, list.written(),
    });
}

fn contains(list: L, name: []const u8) bool {
    for (list) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

/// 逐字节的编辑距离；关键字都是 ASCII 标识符。长度超过 64 时按 64 截断比较。
fn editDistance(a_in: []const u8, b_in: []const u8) usize {
    const a = a_in[0..@min(a_in.len, 64)];
    const b = b_in[0..@min(b_in.len, 64)];
    var prev: [65]usize = undefined;
    var cur: [65]usize = undefined;
    for (0..b.len + 1) |j| prev[j] = j;
    for (a, 0..) |ca, i| {
        cur[0] = i + 1;
        for (b, 0..) |cb, j| {
            const cost: usize = @intFromBool(ca != cb);
            cur[j + 1] = @min(@min(prev[j + 1] + 1, cur[j] + 1), prev[j] + cost);
        }
        prev = cur;
    }
    return prev[b.len];
}

test "edit distance and suggestions" {
    try std.testing.expectEqual(@as(usize, 1), editDistance("wdth", "width"));
    try std.testing.expectEqual(@as(usize, 3), editDistance("abc", "xyz"));
}
