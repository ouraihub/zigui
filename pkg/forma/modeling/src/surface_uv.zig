const std = @import("std");
const fm = @import("zigui_forma_mesh");
const Vec3 = fm.Vec3;
const Tri = fm.Triangulator.Tri;
const Allocator = std.mem.Allocator;
const none = std.math.maxInt(u32);
pub const UV = @Vector(2, f64);

fn xy(p: Vec3) UV {
    return .{ p.x, p.y };
}

fn dot(a: UV, b: UV) f64 {
    return @reduce(.Add, a * b);
}

fn cross(a: UV, b: UV) f64 {
    return a[0] * b[1] - a[1] * b[0];
}

const Vertex = struct { id: u32, boundary: bool = false };

pub const Work = struct {
    mesh: *const fm.Mesh,
    adjacent: []const u32,
    chart_of: []const u32,
    local: []u32,
    arena: *std.heap.ArenaAllocator,
    triangulator: fm.Triangulator = .empty,

    /// Return null for a chart that needs to be split (folded, intersecting or singular).
    pub fn flatten(self: *Work, gpa: Allocator, faces: []const u32, normal: Vec3, corners: []UV) Allocator.Error!?UV {
        _ = self.arena.reset(.retain_capacity);
        const scratch = self.arena.allocator();
        const mesh = self.mesh;
        const chart_id = self.chart_of[faces[0]];
        var verts: std.ArrayList(Vertex) = .empty;
        defer for (verts.items) |v| {
            self.local[v.id] = none;
        };
        var tris: std.ArrayList(Tri) = .empty;
        for (faces) |fi| {
            const f = mesh.faces.items[fi];
            const ring = mesh.faceCorners(fi);
            for (ring) |id| {
                if (self.local[id] != none) continue;
                const index: u32 = @intCast(verts.items.len);
                try verts.append(scratch, .{ .id = id });
                self.local[id] = index;
            }
            for (ring, self.adjacent[f.start..][0..f.len], 0..) |id, neighbor, i| {
                if (faces.len != 1 and neighbor != none and self.chart_of[neighbor] == chart_id) continue;
                verts.items[self.local[id]].boundary = true;
                verts.items[self.local[ring[(i + 1) % ring.len]]].boundary = true;
            }
            const triangles = try self.triangulator.run(gpa, mesh, fi);
            if (triangles.len != f.len - 2) return null;
            for (triangles) |t| try tris.append(scratch, .{ self.local[t[0]], self.local[t[1]], self.local[t[2]] });
        }

        const points = try scratch.alloc(Vec3, verts.items.len);
        const origin = mesh.verts.items[verts.items[0].id];
        const axis: Vec3 = if (@abs(normal.x) < 0.9) .unit_x else .unit_y;
        const u = axis.sub(normal.scale(axis.dot(normal))).normalized();
        const v = normal.cross(u);
        for (points, verts.items) |*p, vert| {
            const d = mesh.verts.items[vert.id].sub(origin);
            p.* = .init(d.dot(u), d.dot(v), 0);
        }

        var area3: f64 = 0;
        var curved = false;
        for (tris.items) |t| {
            const a, const b, const c = triPoints(mesh.verts.items, verts.items, t);
            const n = b.sub(a).cross(c.sub(a));
            const area = n.len();
            if (!(area > 0) or !std.math.isFinite(area)) return null;
            area3 += area;
            curved = curved or n.dot(normal) < area * (1 - 1e-10);
        }
        if (curved and !try solve(scratch, mesh.verts.items, verts.items, tris.items, points)) return null;

        var area2: f64 = 0;
        for (tris.items) |t| {
            const a = xy(points[t[0]]);
            const area = cross(xy(points[t[1]]) - a, xy(points[t[2]]) - a);
            if (!(area > 0) or !std.math.isFinite(area)) return null;
            area2 += area;
        }
        if (tris.items.len > 1 and (fm.intersections.intersects(gpa, points, tris.items, null) catch |err| switch (err) {
            error.InvalidGeometry => true,
            error.OutOfMemory => return error.OutOfMemory,
        })) return null;

        const axis_uv = try bestAxis(scratch, points);
        const box = bounds(points, axis_uv);
        // Preserve the model's relative texel density, regardless of the LSCM pins.
        const density = if (curved) @sqrt(area3 / area2) else 1;
        const scale: UV = @splat(density);
        const size = (box.max - box.min) * scale;
        inline for (0..2) |i| if (!(size[i] > 0) or !std.math.isFinite(size[i])) return null;
        for (faces) |fi| {
            const f = mesh.faces.items[fi];
            for (mesh.faceCorners(fi), corners[f.start..][0..f.len]) |id, *uv| {
                uv.* = (inBasis(xy(points[self.local[id]]), axis_uv) - box.min) * scale;
            }
        }
        return size;
    }
};

fn triPoints(positions: []const Vec3, verts: []const Vertex, t: Tri) [3]Vec3 {
    return .{ positions[verts[t[0]].id], positions[verts[t[1]].id], positions[verts[t[2]].id] };
}

fn farthestBoundary(positions: []const Vec3, vertices: []const Vertex, start: usize) usize {
    const origin = positions[vertices[start].id];
    var best = start;
    var distance: f64 = 0;
    for (vertices, 0..) |v, i| {
        if (!v.boundary) continue;
        const d = positions[v.id].sub(origin).lenSq();
        if (d > distance) {
            distance = d;
            best = i;
        }
    }
    return best;
}

const Row = struct { ids: Tri, coeff: [3]UV };
const Dof = struct { x: UV, r: UV = @splat(0), p: UV = @splat(0), ap: UV = @splat(0), inv_diag: f64 = 0 };

fn mul(a: UV, b: UV) UV {
    return .{ a[0] * b[0] - a[1] * b[1], a[0] * b[1] + a[1] * b[0] };
}

fn conjugate(a: UV) UV {
    return .{ a[0], -a[1] };
}

// Apply A^T A directly from triangle rows; no dense or hashed matrix is needed.
fn normalProduct(rows: []const Row, state: []Dof, comptime input: []const u8, comptime output: []const u8) void {
    for (state) |*d| @field(d, output) = @splat(0);
    for (rows) |row| {
        var residual: UV = @splat(0);
        for (row.ids, row.coeff) |i, c| residual += mul(c, @field(state[i], input));
        for (row.ids, row.coeff) |i, c| @field(state[i], output) += mul(conjugate(c), residual);
    }
}

fn solve(gpa: Allocator, positions: []const Vec3, verts: []const Vertex, tris: []const Tri, points: []Vec3) Allocator.Error!bool {
    const first = for (verts, 0..) |v, i| {
        if (v.boundary) break i;
    } else return false;
    const pin0 = farthestBoundary(positions, verts, first);
    const pin1 = farthestBoundary(positions, verts, pin0);
    if (pin0 == pin1) return false;

    const state = try gpa.alloc(Dof, verts.len);
    const origin = xy(points[pin0]);
    const delta = xy(points[pin1]) - origin;
    const len2 = dot(delta, delta);
    const basis = if (len2 > 0 and std.math.isFinite(len2)) conjugate(delta) / @as(UV, @splat(len2)) else UV{ 0, 0 };
    for (state, points) |*d, p| d.* = .{ .x = mul(xy(p) - origin, basis) };
    state[pin0].x = .{ 0, 0 };
    state[pin1].x = .{ 1, 0 };

    const rows = try gpa.alloc(Row, tris.len);
    for (rows, tris) |*row, t| {
        const a, const b, const c = triPoints(positions, verts, t);
        const e1 = b.sub(a);
        const e2 = c.sub(a);
        const area = e1.cross(e2).len();
        const x1 = e1.len();
        const x2 = e2.dot(e1.div(x1));
        const y2 = area / x1;
        // The two Cauchy–Riemann residuals, weighted by sqrt(triangle area),
        // are the real and imaginary parts of a single complex row.
        const weight: UV = @splat(1 / @sqrt(area));
        const coeff = [3]UV{ UV{ -y2, x2 - x1 } * weight, UV{ y2, -x2 } * weight, UV{ 0, x1 } * weight };
        row.* = .{ .ids = t, .coeff = coeff };
        for (t, coeff) |i, k| state[i].inv_diag += dot(k, k);
    }

    normalProduct(rows, state, "x", "r");
    var rz: f64 = 0;
    for (state, 0..) |*d, i| {
        if (i == pin0 or i == pin1) {
            d.inv_diag = 0;
            continue;
        }
        if (!(d.inv_diag > 0) or !std.math.isFinite(d.inv_diag)) return false;
        d.inv_diag = 1 / d.inv_diag;
        d.r = -d.r;
        d.p = d.r * @as(UV, @splat(d.inv_diag));
        rz += dot(d.r, d.p);
    }
    const tolerance = @max(1e-28, rz * 1e-20);
    // Jacobi-preconditioned CG; both pinned coordinates stay fixed.
    for (0..@min(1024, 4 * state.len)) |_| {
        if (!std.math.isFinite(rz)) return false;
        if (rz <= tolerance) break;
        normalProduct(rows, state, "p", "ap");
        var pap: f64 = 0;
        for (state) |d| pap += dot(d.p, d.ap);
        if (!(pap > 0) or !std.math.isFinite(pap)) return false;
        const alpha: UV = @splat(rz / pap);
        var next_rz: f64 = 0;
        for (state) |*d| {
            if (d.inv_diag == 0) continue;
            d.x += alpha * d.p;
            d.r -= alpha * d.ap;
            next_rz += dot(d.r, d.r) * d.inv_diag;
        }
        const beta: UV = @splat(next_rz / rz);
        for (state) |*d| {
            if (d.inv_diag != 0) d.p = d.r * @as(UV, @splat(d.inv_diag)) + beta * d.p;
        }
        rz = next_rz;
    }
    for (points, state) |*point, d| {
        point.* = .init(d.x[0], d.x[1], 0);
        if (!point.isFinite()) return false;
    }
    return true;
}

const Box = struct {
    min: UV,
    max: UV,
};

fn inBasis(p: UV, axis: UV) UV {
    return .{ dot(axis, p), cross(axis, p) };
}

fn bounds(points: []const Vec3, axis: UV) Box {
    var box: Box = .{ .min = @splat(std.math.inf(f64)), .max = @splat(-std.math.inf(f64)) };
    for (points) |p| {
        const rotated = inBasis(xy(p), axis);
        box.min = @min(box.min, rotated);
        box.max = @max(box.max, rotated);
    }
    return box;
}

fn uvLess(_: void, a: UV, b: UV) bool {
    return a[0] < b[0] or (a[0] == b[0] and a[1] < b[1]);
}

fn hullPush(hull: []UV, len: *usize, base: usize, p: UV) void {
    while (len.* >= base + 2 and cross(hull[len.* - 1] - hull[len.* - 2], p - hull[len.* - 1]) <= 0) len.* -= 1;
    hull[len.*] = p;
    len.* += 1;
}

fn bestAxis(gpa: Allocator, points: []const Vec3) Allocator.Error!UV {
    const sorted = try gpa.alloc(UV, points.len);
    for (sorted, points) |*dst, p| dst.* = xy(p);
    std.sort.pdq(UV, sorted, {}, uvLess);
    const hull = try gpa.alloc(UV, 2 * sorted.len);
    var len: usize = 0;
    for (sorted) |p| hullPush(hull, &len, 0, p);
    const base = len - 1;
    var i = sorted.len - 1;
    while (i > 0) {
        i -= 1;
        hullPush(hull, &len, base, sorted[i]);
    }
    var axis: UV = .{ 1, 0 };
    const initial = bounds(points, axis);
    var area = @reduce(.Mul, initial.max - initial.min);
    // An edge of the convex hull is parallel to one side of the minimum-area box.
    // ponytail: scan the hull for each edge; advance calipers if dense convex rims dominate.
    for (0..len - 1) |j| {
        const edge = hull[j + 1] - hull[j];
        const length = @sqrt(dot(edge, edge));
        if (!(length > 0) or !std.math.isFinite(length)) continue;
        const dir = edge / @as(UV, @splat(length));
        var min: UV = @splat(std.math.inf(f64));
        var max: UV = @splat(-std.math.inf(f64));
        for (hull[0 .. len - 1]) |p| {
            const q = inBasis(p, dir);
            min = @min(min, q);
            max = @max(max, q);
        }
        const candidate = @reduce(.Mul, max - min);
        if (candidate < area * (1 - 1e-12)) {
            axis = dir;
            area = candidate;
        }
    }
    return axis;
}
