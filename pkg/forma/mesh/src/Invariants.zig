//! 网格的拓扑与几何检查结果：水密、环绕一致、非流形边、亏格、体积、包围盒、标签统计。
//! 字段顺序和 JSON 字段名与参照引擎输出的检查结果一致，序列化后可直接逐字段比较。

const std = @import("std");
const math = @import("math.zig");
const Mesh = @import("Mesh.zig");
const Triangulator = @import("Triangulator.zig");
const dsu = @import("components.zig");
const decimal = @import("decimal.zig");
const dsuFind = dsu.dsuFind;
const dsuUnion = dsu.dsuUnion;

const Allocator = std.mem.Allocator;
const Vec3 = math.Vec3;
const Invariants = @This();

/// 一个标签及使用它的面数。`name` 借用网格的标签文本。
pub const TagCount = struct {
    name: []const u8,
    count: usize,
};

verts: usize,
edges: usize,
faces: usize,
tris: usize,
euler: i64,
/// 仅在水密时有意义，否则为 0。
genus: i64,
watertight: bool,
consistent_winding: bool,
non_manifold_edges: usize,
boundary_edges: usize,
degenerate_faces: usize,
nan_verts: usize,
components: usize,
signed_volume: f64,
volume: f64,
surface_area: f64,
bbox_min: [3]f64,
bbox_max: [3]f64,
size: [3]f64,
/// 按标签名字典序排列，只含至少被一个面使用的标签。
/// 切片归本对象所有；其中的 `name` 借用网格，网格 `internTag` 或 `deinit` 后失效。
tags: []TagCount,

pub fn deinit(self: *Invariants, gpa: Allocator) void {
    gpa.free(self.tags);
    self.* = undefined;
}

const HalfEdge = struct {
    u: u32,
    v: u32,
    face: u32,
    /// +1 表示面内方向是 u→v，-1 表示 v→u。
    dir: i8,

    fn key(self: HalfEdge) u64 {
        return (@as(u64, self.u) << 32) | self.v;
    }

    fn lessThan(_: void, a: HalfEdge, b: HalfEdge) bool {
        return a.key() < b.key();
    }
};

/// 计算 `mesh` 的检查结果，调用方用 `deinit` 释放。
pub fn compute(gpa: Allocator, mesh: *const Mesh) Allocator.Error!Invariants {
    const verts = mesh.verts.items;
    const nf = mesh.faces.items.len;

    var nan_verts: usize = 0;
    var bb = math.Aabb.empty();
    for (verts) |v| {
        if (!v.isFinite()) nan_verts += 1;
        bb.include(v);
    }

    var half_edges: std.ArrayList(HalfEdge) = try .initCapacity(gpa, mesh.corners.items.len);
    defer half_edges.deinit(gpa);
    var tri: Triangulator = .empty;
    defer tri.deinit(gpa);

    var degenerate_faces: usize = 0;
    var tris: usize = 0;
    var vol6: f64 = 0;
    var surface_area: f64 = 0;
    for (0..nf) |fi| {
        const fv = mesh.faceCorners(fi);
        const n = fv.len;
        if (n >= 3) {
            tris += n - 2;
            const v0 = verts[fv[0]];
            var area_vec = Vec3.zero;
            if (n == 3) {
                const v1 = verts[fv[1]];
                const v2 = verts[fv[2]];
                area_vec = v1.sub(v0).cross(v2.sub(v0));
                vol6 += v0.dot(v1.cross(v2));
            } else {
                for (1..n - 1) |k| {
                    area_vec = area_vec.add(verts[fv[k]].sub(v0).cross(verts[fv[k + 1]].sub(v0)));
                }
                for (try tri.run(gpa, mesh, fi)) |t| {
                    vol6 += verts[t[0]].dot(verts[t[1]].cross(verts[t[2]]));
                }
            }
            const f_area = 0.5 * area_vec.len();
            surface_area += f_area;
            // Area has squared length units; small faces are not necessarily degenerate.
            var scale_sq: f64 = 0;
            for (fv[1..]) |id| scale_sq = @max(scale_sq, verts[id].sub(v0).lenSq());
            if (!std.math.isFinite(f_area) or f_area <= scale_sq * 1e-12) degenerate_faces += 1;
        } else {
            degenerate_faces += 1;
        }
        for (fv, 0..) |u, i| {
            const v = fv[(i + 1) % n];
            if (u == v) continue;
            const he: HalfEdge = if (u < v)
                .{ .u = u, .v = v, .face = @intCast(fi), .dir = 1 }
            else
                .{ .u = v, .v = u, .face = @intCast(fi), .dir = -1 };
            half_edges.appendAssumeCapacity(he);
        }
    }

    std.sort.pdq(HalfEdge, half_edges.items, {}, HalfEdge.lessThan);

    const parent = try gpa.alloc(u32, nf);
    defer gpa.free(parent);
    for (parent, 0..) |*p, i| p.* = @intCast(i);

    var edges: usize = 0;
    var boundary_edges: usize = 0;
    var non_manifold_edges: usize = 0;
    var consistent_winding = true;
    const he = half_edges.items;
    var i: usize = 0;
    while (i < he.len) {
        var j = i + 1;
        var dir_sum: i32 = he[i].dir;
        while (j < he.len and he[j].key() == he[i].key()) : (j += 1) {
            dir_sum += he[j].dir;
            dsuUnion(parent, he[i].face, he[j].face);
        }
        edges += 1;
        switch (j - i) {
            1 => boundary_edges += 1,
            2 => if (dir_sum != 0) {
                consistent_winding = false;
            },
            else => {
                non_manifold_edges += 1;
                consistent_winding = false;
            },
        }
        i = j;
    }

    var components: usize = 0;
    for (0..nf) |fi| {
        if (dsuFind(parent, @intCast(fi)) == fi) components += 1;
    }

    const euler = @as(i64, @intCast(verts.len)) - @as(i64, @intCast(edges)) +
        @as(i64, @intCast(nf));
    const signed_volume = vol6 / 6.0;
    const watertight = nf > 0 and boundary_edges == 0 and non_manifold_edges == 0 and
        nan_verts == 0 and consistent_winding;
    const genus: i64 = if (watertight)
        @max(0, @divTrunc(2 * @as(i64, @intCast(components)) - euler, 2))
    else
        0;
    const valid = bb.isValid();

    return .{
        .verts = verts.len,
        .edges = edges,
        .faces = nf,
        .tris = tris,
        .euler = euler,
        .genus = genus,
        .watertight = watertight,
        .consistent_winding = consistent_winding,
        .non_manifold_edges = non_manifold_edges,
        .boundary_edges = boundary_edges,
        .degenerate_faces = degenerate_faces,
        .nan_verts = nan_verts,
        .components = components,
        .signed_volume = signed_volume,
        .volume = @abs(signed_volume),
        .surface_area = surface_area,
        .bbox_min = if (valid) bb.min.toArray() else @splat(0),
        .bbox_max = if (valid) bb.max.toArray() else @splat(0),
        .size = if (valid) bb.size().toArray() else @splat(0),
        .tags = try tagHistogram(gpa, mesh),
    };
}

fn tagHistogram(gpa: Allocator, mesh: *const Mesh) Allocator.Error![]TagCount {
    const counts = try gpa.alloc(usize, mesh.tagCount());
    defer gpa.free(counts);
    @memset(counts, 0);
    for (mesh.faces.items) |*f| {
        for (f.tags()) |t| counts[t] += 1;
    }
    var used: usize = 0;
    for (counts) |c| used += @intFromBool(c > 0);
    const out = try gpa.alloc(TagCount, used);
    var k: usize = 0;
    for (counts, 0..) |c, id| {
        if (c == 0) continue;
        out[k] = .{ .name = mesh.tagName(@intCast(id)), .count = c };
        k += 1;
    }
    std.sort.pdq(TagCount, out, {}, struct {
        fn lessThan(_: void, a: TagCount, b: TagCount) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.lessThan);
    return out;
}

/// 体积为零或相对尺寸可忽略（平均厚度不超过包围盒对角线的 1e-9）。
pub fn hasNegligibleVolume(self: *const Invariants) bool {
    if (!(std.math.isFinite(self.signed_volume) and self.signed_volume > 0)) return true;
    const s = self.size;
    const diag = @sqrt(s[0] * s[0] + s[1] * s[1] + s[2] * s[2]);
    if (!(std.math.isFinite(diag) and diag > 0)) return true;
    if (!(std.math.isFinite(self.surface_area) and self.surface_area > 0)) return true;
    return self.volume <= 1e-9 * self.surface_area * diag;
}

/// 是否为合格实体：水密、环绕一致、无非流形边、无 NaN、体积不可忽略。
pub fn isValidSolid(self: *const Invariants) bool {
    return self.watertight and self.consistent_winding and self.non_manifold_edges == 0 and
        self.nan_verts == 0 and !self.hasNegligibleVolume();
}

/// 写出一行摘要，如 `- name: V=8 F=6 WT=ok …`，后接最多 8 个标签。
/// 小数按精确值舍入，正好在中点时取偶数，与参照引擎一致。
pub fn writeSummary(
    self: *const Invariants,
    w: *std.Io.Writer,
    name: []const u8,
) std.Io.Writer.Error!void {
    const wt = if (self.watertight and self.consistent_winding) "ok" else "BAD";
    try w.print("- {s}: V={d} F={d} WT={s} NM={d} B={d} g={d} vol={f}", .{
        name,                self.verts, self.faces,                    wt, self.non_manifold_edges,
        self.boundary_edges, self.genus, decimal.fixed(self.volume, 3),
    });
    try w.writeAll(" bbox=");
    try writeVec2(w, self.bbox_min);
    try w.writeAll("..");
    try writeVec2(w, self.bbox_max);
    try w.writeAll(" size=");
    try writeVec2(w, self.size);
    if (self.tags.len == 0) return;
    try w.writeAll("\n  tags:");
    for (self.tags[0..@min(8, self.tags.len)]) |t| try w.print(" {s}({d})", .{ t.name, t.count });
}

fn writeVec2(w: *std.Io.Writer, v: [3]f64) std.Io.Writer.Error!void {
    const f = decimal.fixed;
    try w.print("[{f},{f},{f}]", .{ f(v[0], 2), f(v[1], 2), f(v[2], 2) });
}

const testing = std.testing;
const fixtures = @import("fixtures.zig");

test "closed box is a watertight genus-0 solid with exact volume and area" {
    const gpa = testing.allocator;
    var m = try fixtures.box(gpa, .init(2, 3, 4));
    defer m.deinit(gpa);
    var inv = try compute(gpa, &m);
    defer inv.deinit(gpa);
    try testing.expectEqual(@as(usize, 8), inv.verts);
    try testing.expectEqual(@as(usize, 12), inv.edges);
    try testing.expectEqual(@as(i64, 2), inv.euler);
    try testing.expectEqual(@as(i64, 0), inv.genus);
    try testing.expect(inv.watertight and inv.isValidSolid());
    try testing.expectApproxEqAbs(@as(f64, 24), inv.volume, 1e-12);
    try testing.expectApproxEqAbs(@as(f64, 52), inv.surface_area, 1e-12);
    try testing.expectEqualSlices(f64, &.{ 2, 3, 4 }, &inv.size);
}

test "box without a top face reports four boundary edges and is not watertight" {
    const gpa = testing.allocator;
    var full = try fixtures.box(gpa, .init(1, 1, 1));
    defer full.deinit(gpa);
    var open: Mesh = .empty;
    defer open.deinit(gpa);
    for (full.verts.items) |v| _ = try open.addVert(gpa, v);
    for (1..full.faces.items.len) |fi| _ = try open.addFace(gpa, full.faceCorners(fi), 0, null);
    var inv = try compute(gpa, &open);
    defer inv.deinit(gpa);
    try testing.expectEqual(@as(usize, 4), inv.boundary_edges);
    try testing.expect(!inv.watertight);
    try testing.expectEqual(@as(i64, 0), inv.genus);
    try testing.expect(!inv.isValidSolid());
}

test "one reversed face breaks winding consistency" {
    const gpa = testing.allocator;
    var full = try fixtures.box(gpa, .init(1, 1, 1));
    defer full.deinit(gpa);
    var m: Mesh = .empty;
    defer m.deinit(gpa);
    for (full.verts.items) |v| _ = try m.addVert(gpa, v);
    for (0..full.faces.items.len) |fi| {
        const c = full.faceCorners(fi);
        const r = if (fi == 0) [4]u32{ c[3], c[2], c[1], c[0] } else c[0..4].*;
        _ = try m.addFace(gpa, &r, 0, null);
    }
    var inv = try compute(gpa, &m);
    defer inv.deinit(gpa);
    try testing.expect(!inv.consistent_winding);
    try testing.expect(!inv.watertight);
    try testing.expectEqual(@as(usize, 0), inv.boundary_edges);
}

test "two disjoint boxes count as two components and sorted tags" {
    const gpa = testing.allocator;
    var m: Mesh = .empty;
    defer m.deinit(gpa);
    try fixtures.addBox(&m, gpa, .init(0, 0, 0), .init(1, 1, 1), "zeta");
    try fixtures.addBox(&m, gpa, .init(3, 0, 0), .init(4, 1, 1), "alpha");
    var inv = try compute(gpa, &m);
    defer inv.deinit(gpa);
    try testing.expectEqual(@as(usize, 2), inv.components);
    try testing.expectEqual(@as(i64, 0), inv.genus);
    try testing.expectEqual(@as(usize, 2), inv.tags.len);
    try testing.expectEqualStrings("alpha", inv.tags[0].name);
    try testing.expectEqualStrings("zeta", inv.tags[1].name);
    try testing.expectEqual(@as(usize, 6), inv.tags[1].count);
}

test "summary line matches the observation format" {
    const gpa = testing.allocator;
    var m = try fixtures.box(gpa, .init(2, 1, 1));
    defer m.deinit(gpa);
    var inv = try compute(gpa, &m);
    defer inv.deinit(gpa);
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try inv.writeSummary(&w, "b");
    try testing.expectEqualStrings(
        "- b: V=8 F=6 WT=ok NM=0 B=0 g=0 vol=2.000 bbox=[-1.00,-0.50,-0.50]..[1.00,0.50,0.50] " ++
            "size=[2.00,1.00,1.00]\n  tags: box(6)",
        w.buffered(),
    );
}

test "compute reports every allocation failure without leaking" {
    const S = struct {
        fn run(gpa: Allocator) !void {
            var m = try fixtures.box(gpa, .init(1, 2, 3));
            defer m.deinit(gpa);
            var inv = try compute(gpa, &m);
            inv.deinit(gpa);
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, S.run, .{});
}
