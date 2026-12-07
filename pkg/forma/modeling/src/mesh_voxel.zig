//! Voxelize by scanline crossings, then reconstruct the boundary with surface nets.
const std = @import("std");
const geom = @import("zigui_forma_mesh");
const Allocator = std.mem.Allocator;
const Mesh = geom.Mesh;
const Vec3 = geom.Vec3;
const Error = Mesh.Error || error{InvalidGeometry};
const no_vertex = std.math.maxInt(u32);
const max_axis_cells = 128;
// Work in grid units. Choose different non-integral phases to avoid rays grazing shared vertices/edges.
const phase: Vec3 = .init(2.23606798, 2.41421356, 2.61803399);

const Hit = struct {
    t: f64,
    sign: i8,

    fn lessThan(_: void, a: Hit, b: Hit) bool {
        return a.t < b.t;
    }
};

const Scanlines = struct {
    rays: []std.ArrayList(Hit),
    row_stride: usize,

    fn init(gpa: Allocator, dims: [3]usize, axis: usize) Allocator.Error!Scanlines {
        const u = dims[(axis + 1) % 3];
        const v = dims[(axis + 2) % 3];
        const rays = try gpa.alloc(std.ArrayList(Hit), u * v);
        @memset(rays, .empty);
        return .{ .rays = rays, .row_stride = u };
    }

    fn deinit(self: Scanlines, gpa: Allocator) void {
        for (self.rays) |*ray| ray.deinit(gpa);
        gpa.free(self.rays);
    }

    fn add(self: Scanlines, gpa: Allocator, tri: [3][3]f64, axis: usize) Allocator.Error!void {
        const u = (axis + 1) % 3;
        const v = (axis + 2) % 3;
        const a, const b, const c = tri;
        const bu, const bv = .{ b[u] - a[u], b[v] - a[v] };
        const cu, const cv = .{ c[u] - a[u], c[v] - a[v] };
        const det = bu * cv - bv * cu;
        if (@abs(det) < 1e-15) return;
        const lo_u: usize = @intFromFloat(@ceil(@min(a[u], b[u], c[u])));
        const hi_u: usize = @intFromFloat(@floor(@max(a[u], b[u], c[u])));
        const lo_v: usize = @intFromFloat(@ceil(@min(a[v], b[v], c[v])));
        const hi_v: usize = @intFromFloat(@floor(@max(a[v], b[v], c[v])));
        if (lo_u > hi_u or lo_v > hi_v) return;
        const sign: i8 = if (det > 0) 1 else -1;
        for (lo_v..hi_v + 1) |j| {
            const dv = asFloat(j) - a[v];
            for (lo_u..hi_u + 1) |i| {
                const du = asFloat(i) - a[u];
                const s = (du * cv - dv * cu) / det;
                if (s < 0 or s > 1) continue;
                const t = (bu * dv - bv * du) / det;
                if (t < 0 or s + t > 1) continue;
                try self.rays[j * self.row_stride + i].append(gpa, .{
                    .t = a[axis] + s * (b[axis] - a[axis]) + t * (c[axis] - a[axis]),
                    .sign = sign,
                });
            }
        }
    }

    fn hitOnEdge(self: Scanlines, pos: [3]usize, axis: usize) f64 {
        const hits = self.rays[pos[(axis + 2) % 3] * self.row_stride + pos[(axis + 1) % 3]].items;
        const low = asFloat(pos[axis]);
        var lo: usize = 0;
        var hi = hits.len;
        const mid = low + 0.5;
        while (lo < hi) {
            const m = (lo + hi) / 2;
            if (hits[m].t < mid) lo = m + 1 else hi = m;
        }
        const before = if (lo > 0) hits[lo - 1].t - low else -1;
        const after = if (lo < hits.len) hits[lo].t - low else 2;
        const nearest = if (before >= 0 and (@abs(before - 0.5) <= @abs(after - 0.5))) before else if (after <= 1) after else 0.5;
        // Avoid colocating surface-net vertices when a cut falls exactly on a grid corner.
        return std.math.clamp(nearest, 0.01, 0.99);
    }
};

fn asFloat(i: usize) f64 {
    return @floatFromInt(i);
}

fn gridStep(i: usize, axis: usize) usize {
    return (i >> @intCast(axis)) & 1;
}

/// Zero voxel size picks an automatic resolution. The longest dimension is limited to 128 cells.
pub fn remeshVoxel(gpa: Allocator, mesh: *const Mesh, voxel_size: f64, op_id: u32) Error!Mesh {
    if (!std.math.isFinite(voxel_size) or voxel_size < 0 or mesh.faces.items.len == 0 or mesh.verts.items.len == 0)
        return error.InvalidGeometry;
    for (mesh.verts.items) |p| if (!p.isFinite()) return error.InvalidGeometry;
    const bb = mesh.aabb();
    const size = bb.size();
    const longest = @max(size.x, size.y, size.z);
    if (!(longest > 0 and std.math.isFinite(longest))) return error.InvalidGeometry;
    const auto = size.div(longest).len() * (longest / 28);
    const h = @max(if (voxel_size == 0) auto else voxel_size, longest / max_axis_cells);
    if (!(h > 0 and std.math.isFinite(h))) return error.InvalidGeometry;

    var dims: [3]usize = undefined;
    for (size.toArray(), &dims) |length, *count| count.* = @as(usize, @intFromFloat(@ceil(length / h))) + 6;
    const nx, const ny, const nz = dims;
    const stride = [3]usize{ 1, nx, nx * ny };
    const total = nx * ny * nz;
    var lines: [3]Scanlines = undefined;
    var built: usize = 0;
    defer for (lines[0..built]) |line| line.deinit(gpa);
    for (&lines, 0..) |*line, axis| {
        line.* = try .init(gpa, dims, axis);
        built += 1;
    }
    const grid = try gpa.alloc([3]f64, mesh.verts.items.len);
    defer gpa.free(grid);
    for (mesh.verts.items, grid) |p, *g| g.* = p.sub(bb.min).div(h).add(phase).toArray();
    var triangulator: geom.Triangulator = .empty;
    defer triangulator.deinit(gpa);
    for (0..mesh.faces.items.len) |fi| {
        for (try triangulator.run(gpa, mesh, fi)) |tri| {
            const p = [3][3]f64{ grid[tri[0]], grid[tri[1]], grid[tri[2]] };
            for (lines, 0..) |line, axis| try line.add(gpa, p, axis);
        }
    }

    const inside = try gpa.alloc(bool, total);
    defer gpa.free(inside);
    {
        const votes = try gpa.alloc(u8, total);
        defer gpa.free(votes);
        @memset(votes, 0);
        for (lines, 0..) |line, axis| addVotes(votes, line, dims, stride, axis);
        for (inside, votes) |*cell_inside, vote| cell_inside.* = vote >= 2;
    }
    resolveCheckerboards(inside, dims, stride);

    var result: Mesh = .empty;
    errdefer result.deinit(gpa);
    const source_face = mesh.faces.items[0];
    const mat_id = if (mesh.materials.items.len != 0) try result.addMaterial(gpa, mesh.materials.items[source_face.mat_id]) else 0;
    var smooth = source_face.smooth;
    for (mesh.faces.items[1..]) |face| {
        if (!std.meta.eql(face.smooth, smooth)) {
            smooth = null;
            break;
        }
    }
    const tag = try result.internTag(gpa, "remesh");
    const cell = try gpa.alloc(u32, total);
    defer gpa.free(cell);
    @memset(cell, no_vertex);
    var corners: [8]usize = undefined;
    for (&corners, 0..) |*offset, i|
        offset.* = gridStep(i, 0) + gridStep(i, 1) * nx + gridStep(i, 2) * stride[2];

    for (0..nz - 1) |z| for (0..ny - 1) |y| for (0..nx - 1) |x| {
        const i = (z * ny + y) * nx + x;
        var mask: u8 = 0;
        for (corners, 0..) |offset, bit| {
            if (inside[i + offset]) mask |= @as(u8, 1) << @intCast(bit);
        }
        if (mask == 0 or mask == 255) continue;
        var sum = Vec3.zero;
        var count: f64 = 0;
        for (0..8) |a| {
            for (lines, 0..) |line, axis| {
                const bit = @as(usize, 1) << @intCast(axis);
                if ((a & bit) != 0 or inside[i + corners[a]] == inside[i + corners[a | bit]]) continue;
                const f = line.hitOnEdge(.{ x + gridStep(a, 0), y + gridStep(a, 1), z + gridStep(a, 2) }, axis);
                var p = [_]f64{ asFloat(gridStep(a, 0)), asFloat(gridStep(a, 1)), asFloat(gridStep(a, 2)) };
                p[axis] += f;
                sum = sum.add(.init(p[0], p[1], p[2]));
                count += 1;
            }
        }
        const p = Vec3.init(asFloat(x), asFloat(y), asFloat(z)).sub(phase).add(sum.div(count)).scale(h).add(bb.min);
        if (!p.isFinite()) return error.InvalidGeometry;
        cell[i] = try result.addVert(gpa, p);
    };

    // Each sign-changing grid edge contributes a quad through its four neighboring cell vertices.
    for (1..nz - 1) |z| for (1..ny - 1) |y| for (1..nx - 1) |x| {
        const i = (z * ny + y) * nx + x;
        for (stride, 0..) |step, axis| {
            if (inside[i] == inside[i + step]) continue;
            const u = stride[(axis + 1) % 3];
            const v = stride[(axis + 2) % 3];
            var q = [4]u32{ cell[i - u - v], cell[i - v], cell[i], cell[i - u] };
            if (!inside[i]) std.mem.reverse(u32, &q);
            const fi = try result.addFace(gpa, &q, op_id, tag);
            result.faces.items[fi].mat_id = mat_id;
            result.faces.items[fi].smooth = smooth;
        }
    };
    if (result.faces.items.len == 0) return error.InvalidGeometry;
    return result;
}

fn addVotes(votes: []u8, lines: Scanlines, dims: [3]usize, stride: [3]usize, axis: usize) void {
    const u = (axis + 1) % 3;
    const v = (axis + 2) % 3;
    for (lines.rays, 0..) |ray, row| {
        const hits = ray.items;
        std.mem.sortUnstable(Hit, hits, {}, Hit.lessThan);
        if (hits.len < 2) continue;
        var net: i64 = 0;
        for (hits) |hit| net += hit.sign;
        const base = (row % dims[u]) * stride[u] + (row / dims[u]) * stride[v];
        var winding: i64 = 0;
        var j: usize = 0;
        for (1..dims[axis] - 1) |x| {
            while (j < hits.len and hits[j].t <= asFloat(x)) : (j += 1) winding += hits[j].sign;
            // Winding merges overlapping outward shells while preserving inward cavities.
            // On unbalanced rows, only count complete crossing pairs.
            const in_ray = if (net == 0) winding != 0 else j < hits.len and j % 2 == 1;
            votes[base + x * stride[axis]] += @intFromBool(in_ray);
        }
    }
}

fn resolveCheckerboards(inside: []bool, dims: [3]usize, stride: [3]usize) void {
    const nx, const ny, const nz = dims;
    // A 2x2 checkerboard yields four quads on one dual edge. Fill the diagonal gaps.
    // ponytail: bounded local repair; a face-consistent multi-vertex contourer could retain sub-voxel diagonal gaps.
    for (0..4) |_| {
        var changed = false;
        for (1..nz - 2) |z| for (1..ny - 2) |y| for (1..nx - 2) |x| {
            const i = (z * ny + y) * nx + x;
            for (stride, 0..) |a, axis| {
                const b = stride[(axis + 1) % 3];
                const d = inside[i];
                if (d == inside[i + a] or d == inside[i + b] or d != inside[i + a + b]) continue;
                inside[i] = true;
                inside[i + a] = true;
                inside[i + b] = true;
                inside[i + a + b] = true;
                changed = true;
            }
        };
        if (!changed) break;
    }
}

const testing = std.testing;
const primitives = @import("primitives.zig");

test "voxel remesh is watertight and merges overlapping shells at the chosen resolution" {
    const gpa = testing.allocator;
    var box = try primitives.box(gpa, 2, 1, 1, 1);
    defer box.deinit(gpa);
    var overlap = try box.clone(gpa);
    defer overlap.deinit(gpa);
    overlap.translate(.init(1, 0, 0));
    try box.appendMesh(gpa, &overlap);
    var fine = try remeshVoxel(gpa, &box, 0.11, 2);
    defer fine.deinit(gpa);
    var coarse = try remeshVoxel(gpa, &box, 0.25, 3);
    defer coarse.deinit(gpa);
    var inv = try geom.Invariants.compute(gpa, &fine);
    defer inv.deinit(gpa);
    try testing.expect(inv.isValidSolid());
    try testing.expectEqual(@as(usize, 1), inv.components);
    try testing.expectApproxEqAbs(@as(f64, 3), inv.signed_volume, 0.15);
    try testing.expect(fine.faces.items.len > coarse.faces.items.len);
    for (fine.faces.items) |face| {
        try testing.expectEqual(@as(u32, 4), face.len);
        try testing.expectEqual(@as(u32, 2), face.op_id);
    }
    try testing.expectError(error.InvalidGeometry, remeshVoxel(gpa, &box, -0.01, 4));
}

test "voxel voting reconstructs a box with an entire wall missing" {
    const gpa = testing.allocator;
    var open = try primitives.box(gpa, 2, 1, 1, 1);
    defer open.deinit(gpa);
    // The final face is the +X wall, so X scanlines alone cannot classify the interior.
    open.faces.items.len -= 1;
    open.corners.items.len -= 4;
    var solid = try remeshVoxel(gpa, &open, 0.08, 2);
    defer solid.deinit(gpa);
    var inv = try geom.Invariants.compute(gpa, &solid);
    defer inv.deinit(gpa);
    try testing.expect(inv.isValidSolid());
    try testing.expectApproxEqAbs(@as(f64, 2), inv.volume, 0.1);
}
