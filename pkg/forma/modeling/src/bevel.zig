//! Chamfer or round selected edges of a closed, planar-faced solid.
const std = @import("std");
const fm = @import("zigui_forma_mesh");
const hull = @import("shell_hull.zig");
const general = @import("bevel_general.zig");
const Allocator = std.mem.Allocator;
const Mesh = fm.Mesh;

pub const Selector = enum {
    vertical,
    horizontal,
    top_rim,
    bottom_rim,
    outer_rim,
    sharp,
    all,
    rim,
    boundary,
};

pub const Error = hull.Error || error{ InvalidWidth, NoMatchingEdges };

const HalfEdge = struct {
    a: u32,
    b: u32,
    face: usize,

    fn lessThan(_: void, left: HalfEdge, right: HalfEdge) bool {
        return hull.edgeKey(left.a, left.b) < hull.edgeKey(right.a, right.b);
    }
};

const Selection = struct {
    selector: Selector,
    bb: fm.Aabb,
    min_cos: f64,

    pub fn matches(self: Selection, a: fm.Vec3, b: fm.Vec3, cosine: f64, eps: f64) bool {
        if (cosine >= 1 - 1e-12) return false;
        const dz = @abs(a.z - b.z);
        const top = @abs(a.z - self.bb.max.z) <= 4 * eps and @abs(b.z - self.bb.max.z) <= 4 * eps;
        const bot = @abs(a.z - self.bb.min.z) <= 4 * eps and @abs(b.z - self.bb.min.z) <= 4 * eps;
        return switch (self.selector) {
            .vertical => dz > 0.7 * a.sub(b).len(),
            .horizontal => dz < 0.2 * a.sub(b).len(),
            .top_rim => top,
            .bottom_rim => bot,
            .outer_rim, .rim => top or bot,
            .sharp => cosine <= self.min_cos,
            .all => true,
            .boundary => false,
        };
    }
};

/// `width` is the distance from the edge to the tangent line on each incident face.
/// The returned mesh is owned by the caller. Coplanar tessellation edges are not bevels.
/// On nonconvex solids a bevel may taper to its endpoint where strips cannot meet at a miter.
pub fn apply(
    gpa: Allocator,
    mesh: *const Mesh,
    selector: Selector,
    width: f64,
    segments: usize,
    op_id: u32,
) Error!Mesh {
    return applyWithSharpAngle(gpa, mesh, selector, width, segments, op_id, 35);
}

pub fn applyWithSharpAngle(
    gpa: Allocator,
    mesh: *const Mesh,
    selector: Selector,
    width: f64,
    segments: usize,
    op_id: u32,
    min_deg: f64,
) Error!Mesh {
    if (selector == .sharp and (!std.math.isFinite(min_deg) or min_deg < 0 or min_deg > 180))
        return error.UnsupportedGeometry;
    if (!std.math.isFinite(width) or width < 0) return error.InvalidWidth;
    if (width == 0) return mesh.clone(gpa);

    const steps = std.math.clamp(segments, 1, 8);
    const selection: Selection = .{
        .selector = selector,
        .bb = mesh.aabb(),
        .min_cos = if (selector == .sharp) @cos(fm.math.degToRad(min_deg)) else 0,
    };
    const shape = hull.Shape.init(gpa, mesh) catch |err| switch (err) {
        error.UnsupportedGeometry => return general.apply(gpa, mesh, selection, width, steps, op_id),
        else => return err,
    };
    defer gpa.free(shape.planes);
    if (width <= 4 * shape.eps) return error.ImpossibleOffset;
    const edges = try gpa.alloc(HalfEdge, mesh.corners.items.len);
    defer gpa.free(edges);
    var k: usize = 0;
    for (mesh.faces.items, 0..) |_, fi| {
        const corners = mesh.faceCorners(fi);
        for (corners, 0..) |a, i| {
            edges[k] = .{ .a = a, .b = corners[(i + 1) % corners.len], .face = fi };
            k += 1;
        }
    }
    std.sort.pdq(HalfEdge, edges[0..k], {}, HalfEdge.lessThan);

    var poly = try hull.Hull.init(gpa, mesh, shape.origin);
    defer poly.deinit(gpa);
    var selected = false;
    var i: usize = 0;
    while (i + 1 < k) : (i += 2) {
        const e = edges[i];
        const other = edges[i + 1];
        if (e.a != other.b or e.b != other.a) return error.InvalidSolid;
        const a = mesh.verts.items[e.a];
        const b = mesh.verts.items[e.b];
        const n = shape.planes[e.face].normal;
        const m = shape.planes[other.face].normal;
        const cosine = std.math.clamp(n.dot(m), -1, 1);
        if (!selection.matches(a, b, cosine, shape.eps)) continue;
        selected = true;
        const angle = std.math.acos(cosine);
        const sine = n.cross(m).len();
        if (sine <= 1e-12) return error.UnsupportedGeometry;

        // In a section normal to the edge, the circular fillet is tangent to the two faces.
        // Each sampled secant becomes a clipping plane, leaving the unselected faces planar.
        const tangent = m.sub(n.scale(cosine)).div(sine);
        const origin = a.sub(shape.origin);
        const half = 0.5 * angle;
        const delta = angle / @as(f64, @floatFromInt(steps));
        const radius = width / @tan(half);
        for (0..steps) |step| {
            const mid = (@as(f64, @floatFromInt(step)) + 0.5) * delta;
            const normal = n.scale(@cos(mid)).add(tangent.scale(@sin(mid)));
            // cos(mid-half)/cos(half) - cos(delta/2), factored for shallow edges.
            const h = delta * 0.25;
            const setback = radius * (2 * @sin(mid * 0.5) * @sin(half - mid * 0.5) /
                @cos(half) + 2 * @sin(h) * @sin(h));
            _ = try poly.clip(gpa, .{
                .normal = normal,
                .distance = normal.dot(origin) - setback,
            }, shape.eps);
        }
    }
    if (!selected) return error.NoMatchingEdges;
    try poly.requireSourcePlanes(gpa, shape);
    var out = try poly.emit(gpa, mesh, shape.origin, "bevel", true, op_id);
    errdefer out.deinit(gpa);
    try hull.checkResult(gpa, &out, shape.volume, 1);
    return out;
}

const primitives = @import("primitives.zig");
const testing = std.testing;

test "vertical bevel has exact chamfer setback and keeps a box's height" {
    const gpa = testing.allocator;
    var box = try primitives.box(gpa, 4, 2, 1, 1);
    defer box.deinit(gpa);
    var chamfer = try apply(gpa, &box, .vertical, 0.25, 1, 2);
    defer chamfer.deinit(gpa);
    var round = try apply(gpa, &box, .vertical, 0.25, 4, 3);
    defer round.deinit(gpa);
    var first = try fm.Invariants.compute(gpa, &chamfer);
    defer first.deinit(gpa);
    var fourth = try fm.Invariants.compute(gpa, &round);
    defer fourth.deinit(gpa);
    try testing.expect(first.isValidSolid() and fourth.isValidSolid());
    try testing.expectApproxEqAbs(@as(f64, 7.875), first.signed_volume, 1e-12);
    const sector: f64 = 4 * 0.5 * 0.25 * 0.25 * @sin(std.math.pi / 8.0);
    try testing.expectApproxEqAbs(8 - 4 * (0.25 * 0.25 - sector), fourth.signed_volume, 1e-12);
    try testing.expectEqual([3]f64{ 4, 2, 1 }, fourth.size);
}

test "cylinder rims can be rounded independently without touching the opposite cap" {
    const gpa = testing.allocator;
    var cylinder = try primitives.cylinder(gpa, 1, 2, 24, 1);
    defer cylinder.deinit(gpa);
    var top = try apply(gpa, &cylinder, .top_rim, 0.2, 3, 2);
    defer top.deinit(gpa);
    var both = try apply(gpa, &top, .bottom_rim, 0.2, 3, 3);
    defer both.deinit(gpa);
    var together = try apply(gpa, &cylinder, .outer_rim, 0.2, 3, 4);
    defer together.deinit(gpa);
    var tri: fm.Triangulator = .empty;
    defer tri.deinit(gpa);
    try testing.expectApproxEqAbs(
        try tri.signedVolume(gpa, &together),
        try tri.signedVolume(gpa, &both),
        1e-11,
    );
}

test "missing, invalid and excessive bevels fail without clipping to a smaller width" {
    const gpa = testing.allocator;
    var box = try primitives.box(gpa, 4, 2, 1, 1);
    defer box.deinit(gpa);
    try testing.expectError(error.NoMatchingEdges, apply(gpa, &box, .boundary, 0.1, 1, 2));
    try testing.expectError(error.InvalidWidth, apply(gpa, &box, .all, std.math.nan(f64), 1, 2));
    try testing.expectError(error.ImpossibleOffset, apply(gpa, &box, .horizontal, 0.6, 1, 2));
}

test "sharp bevel rounds a rotated tetrahedron without relying on a Z prism" {
    const gpa = testing.allocator;
    var tetra = try primitives.cone(gpa, 1, 0, 2, 3, 1);
    defer tetra.deinit(gpa);
    tetra.rotateDeg(13, 24, 8);
    var chamfer = try apply(gpa, &tetra, .sharp, 0.08, 1, 2);
    defer chamfer.deinit(gpa);
    var round = try apply(gpa, &tetra, .all, 0.08, 3, 3);
    defer round.deinit(gpa);
    var tri: fm.Triangulator = .empty;
    defer tri.deinit(gpa);
    const chamfer_volume = try tri.signedVolume(gpa, &chamfer);
    const round_volume = try tri.signedVolume(gpa, &round);
    try testing.expect(chamfer_volume < round_volume);
    try testing.expect(round_volume < try tri.signedVolume(gpa, &tetra));
}

test "concave extrusion bevels both senses of vertical crease and only the requested rims" {
    const gpa = testing.allocator;
    const extrude2d = @import("profile_prims.zig").extrude2d;
    var l = try extrude2d(gpa, &.{ .{ 0, 0 }, .{ 4, 0 }, .{ 4, 1 }, .{ 2, 1 }, .{ 2, 3 }, .{ 0, 3 } }, &.{}, 0, 2, 1);
    defer l.deinit(gpa);
    const w: f64 = 0.2;
    var vertical = try apply(gpa, &l, .vertical, w, 1, 2);
    defer vertical.deinit(gpa);
    var round = try apply(gpa, &l, .vertical, w, 4, 3);
    defer round.deinit(gpa);
    var top = try apply(gpa, &l, .top_rim, w, 1, 4);
    defer top.deinit(gpa);
    var rims = try apply(gpa, &l, .horizontal, w, 3, 5);
    defer rims.deinit(gpa);
    var all = try apply(gpa, &l, .sharp, w, 3, 6);
    defer all.deinit(gpa);

    for ([_]*const Mesh{ &vertical, &round, &top, &rims, &all }) |result| {
        var inv = try fm.Invariants.compute(gpa, result);
        defer inv.deinit(gpa);
        try testing.expect(inv.isValidSolid() and inv.degenerate_faces == 0);
        try testing.expectEqual(@as(i64, 2), inv.euler);
    }
    var tri: fm.Triangulator = .empty;
    defer tri.deinit(gpa);
    // Five outside corners lose a triangle; one reentrant corner gains one.
    try testing.expectApproxEqAbs(16 - 4 * w * w, try tri.signedVolume(gpa, &vertical), 1e-12);
    const round_volume = try tri.signedVolume(gpa, &round);
    try testing.expect(round_volume > 16 - 4 * w * w and round_volume < 16);
    for (round.verts.items) |p| try testing.expect(p.z == 0 or p.z == 2);
    // The top outline offsets by d through the band, losing 14*d - 4*d*d in section.
    try testing.expectApproxEqAbs(16 - 7 * w * w + 4.0 / 3.0 * w * w * w, try tri.signedVolume(gpa, &top), 1e-12);
    const bottom = top.findTag("bottom").?;
    const cap = for (top.faces.items, 0..) |face, fi| {
        if (face.hasTag(bottom)) break fi;
    } else return error.TestUnexpectedResult;
    try testing.expectEqual(@as(u32, 6), top.faces.items[cap].len);
    try testing.expectApproxEqAbs(@as(f64, 16), top.faceAreaVector(cap).len(), 1e-12);
    try testing.expectError(error.NoMatchingEdges, apply(gpa, &l, .boundary, w, 1, 7));
    try testing.expectError(error.NoMatchingEdges, applyWithSharpAngle(gpa, &l, .sharp, w, 1, 8, 95));
    try testing.expectError(error.ImpossibleOffset, apply(gpa, &l, .vertical, 0.75, 1, 9));
}

test "nonprismatic bevel tapers into a vertex with four incident faces" {
    const gpa = testing.allocator;
    var dented: Mesh = .empty;
    defer dented.deinit(gpa);
    const square = [_][2]f64{ .{ -2, -2 }, .{ 2, -2 }, .{ 2, 2 }, .{ -2, 2 } };
    for ([_]f64{ -2, 2 }) |z| for (square) |p| {
        _ = try dented.addVert(gpa, .init(p[0], p[1], z));
    };
    _ = try dented.addVert(gpa, .init(0, 0, 1));
    _ = try dented.addFace(gpa, &.{ 0, 3, 2, 1 }, 1, null);
    for (0..4) |i| {
        const a: u32 = @intCast(i);
        const b: u32 = @intCast((i + 1) % 4);
        _ = try dented.addFace(gpa, &.{ a, b, b + 4, a + 4 }, 1, null);
        _ = try dented.addFace(gpa, &.{ a + 4, b + 4, 8 }, 1, null);
    }
    const w: f64 = 0.25;
    var result = try apply(gpa, &dented, .vertical, w, 1, 2);
    defer result.deinit(gpa);
    var inv = try fm.Invariants.compute(gpa, &result);
    defer inv.deinit(gpa);
    try testing.expect(inv.isValidSolid());
    // Four triangular prisms taper into pyramids over their last 1.5 widths.
    try testing.expectApproxEqAbs(64 - 16.0 / 3.0 - 2 * w * w * (4 - w), inv.signed_volume, 1e-12);
}

test "a rim offset that crosses a narrow neck is rejected rather than welded" {
    const gpa = testing.allocator;
    var solid = try @import("profile_prims.zig").extrude2d(gpa, &.{
        .{ 0, 0 }, .{ 2, 0 }, .{ 2, 0.8 }, .{ 4, 0.8 }, .{ 4, 0 }, .{ 6, 0 },
        .{ 6, 2 }, .{ 4, 2 }, .{ 4, 1.2 }, .{ 2, 1.2 }, .{ 2, 2 }, .{ 0, 2 },
    }, &.{}, 0, 2, 1);
    defer solid.deinit(gpa);
    try testing.expectError(error.ImpossibleOffset, apply(gpa, &solid, .top_rim, 0.25, 1, 2));
}
