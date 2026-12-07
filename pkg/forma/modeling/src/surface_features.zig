//! Surface shading, texture charts, simplification and thickness.
const std = @import("std");
const fm = @import("zigui_forma_mesh");
const Mesh = fm.Mesh;
const Vec3 = fm.Vec3;
const Allocator = std.mem.Allocator;
const uv_chart = @import("surface_uv.zig");
const uv_pack = @import("surface_uv_pack.zig");

pub const decimate = @import("surface_decimate.zig").apply;
pub const Error = Mesh.Error || error{ EmptyMesh, InvalidSurface, InvalidThickness, InvalidOffset, InvalidAngle, InvalidMargin, InvalidRatio, ImpossibleOffset };

pub fn smooth(mesh: *Mesh, angle_deg: f64, weighted: bool) Error!void {
    if (!std.math.isFinite(angle_deg)) return error.InvalidAngle;
    for (mesh.faces.items) |*f| f.smooth = .{ .angle_deg = std.math.clamp(angle_deg, 0, 180), .weighted = weighted };
}

pub fn flat(mesh: *Mesh) void {
    for (mesh.faces.items) |*f| f.smooth = null;
}

const none = std.math.maxInt(u32);
const Edge = struct {
    start: u32,
    end: u32,
    first: u32,
    first_corner: u32,
    second: u32 = none,
    second_corner: u32 = none,
    manifold: bool = true,
};
const Edges = std.AutoArrayHashMapUnmanaged(u64, Edge);

fn collectEdges(gpa: Allocator, mesh: *const Mesh, normals: []const Vec3) Error!Edges {
    var edges: Edges = .empty;
    errdefer edges.deinit(gpa);
    for (mesh.faces.items, normals, 0..) |f, normal, fi| {
        if (normal.eql(.zero)) continue;
        const vs = mesh.faceCorners(fi);
        for (vs, 0..) |a, i| {
            const b = vs[(i + 1) % vs.len];
            if (a == b or mesh.verts.items[a].eql(mesh.verts.items[b])) return error.InvalidSurface;
            const key = (@as(u64, @min(a, b)) << 32) | @max(a, b);
            const entry = try edges.getOrPut(gpa, key);
            const corner = f.start + @as(u32, @intCast(i));
            if (!entry.found_existing) {
                entry.value_ptr.* = .{ .start = a, .end = b, .first = @intCast(fi), .first_corner = corner };
            } else if (entry.value_ptr.second != none or a != entry.value_ptr.end) {
                entry.value_ptr.manifold = false;
            } else {
                entry.value_ptr.second = @intCast(fi);
                entry.value_ptr.second_corner = corner;
            }
        }
    }
    return edges;
}

fn unit(a: Vec3) Vec3 {
    const length = a.len();
    return if (length > 0 and std.math.isFinite(length)) a.div(length) else .zero;
}

fn offsetFace(gpa: Allocator, out: *Mesh, ids: []const u32, face: Mesh.Face, tag: Mesh.TagId, op_id: u32, inherit: bool) Error!u32 {
    const fi = try out.addFace(gpa, ids, op_id, null);
    out.faces.items[fi].mat_id = face.mat_id;
    out.faces.items[fi].smooth = face.smooth;
    if (inherit) {
        out.faces.items[fi].tag_ids = face.tag_ids;
        out.faces.items[fi].tag_count = face.tag_count;
    }
    if (out.faces.items[fi].tag_count < Mesh.max_tags) try out.addFaceTag(fi, tag);
    return fi;
}

/// Create a closed skin around an oriented surface; -1 offsets inward, +1 outward.
/// `open_top` omits upward roof faces at the maximum Z before bridging the exposed rim.
pub fn solidify(gpa: Allocator, mesh: *const Mesh, thickness: f64, offset: f64, open_top: bool, op_id: u32) Error!Mesh {
    if (!std.math.isFinite(thickness) or thickness == 0) return error.InvalidThickness;
    if (!std.math.isFinite(offset)) return error.InvalidOffset;
    if (mesh.faces.items.len == 0) return error.EmptyMesh;
    const off = std.math.clamp(offset, -1, 1);
    const bb = mesh.aabb();
    const top_tol = @max(1e-9, 1e-4 * bb.size().z);
    const normals = try gpa.alloc(Vec3, mesh.faces.items.len);
    defer gpa.free(normals);
    var kept: usize = 0;
    var max_corners: usize = 0;
    for (normals, 0..) |*n, fi| {
        n.* = unit(mesh.faceAreaVector(fi));
        if (n.eql(.zero)) return error.InvalidSurface;
        const corners = mesh.faceCorners(fi);
        if (open_top and n.z > 0.85) {
            var deficit: f64 = 0;
            for (corners) |v| deficit += (bb.max.z - mesh.verts.items[v].z) / @as(f64, @floatFromInt(corners.len));
            if (@abs(deficit) < top_tol) {
                n.* = .zero;
                continue;
            }
        }
        kept += 1;
        max_corners = @max(max_corners, corners.len);
    }
    if (kept == 0) return error.InvalidSurface;
    var edges = try collectEdges(gpa, mesh, normals);
    defer edges.deinit(gpa);
    for (edges.values()) |edge| if (!edge.manifold) return error.InvalidSurface;

    const Vert = struct { disp: Vec3 = .zero, dot: f64 = 1, first: u32 = none, used: bool = false };
    const verts = try gpa.alloc(Vert, mesh.verts.items.len);
    defer gpa.free(verts);
    @memset(verts, .{});
    for (normals, 0..) |n, fi| {
        if (n.eql(.zero)) continue;
        for (mesh.faceCorners(fi), 0..) |v, i| {
            verts[v].used = true;
            verts[v].disp = verts[v].disp.add(n.scale(mesh.cornerAngle(fi, i, n)));
        }
    }
    for (verts) |*v| if (v.used) {
        v.disp = unit(v.disp);
        if (v.disp.eql(.zero)) return error.InvalidSurface;
    };
    for (normals, 0..) |n, fi| {
        if (n.eql(.zero)) continue;
        for (mesh.faceCorners(fi)) |v| {
            const dot = n.dot(verts[v].disp);
            if (dot > 0.1) verts[v].dot = @min(dot, verts[v].dot);
        }
    }
    var out = try mesh.cloneTables(gpa);
    errdefer out.deinit(gpa);
    const outer = try out.internTag(gpa, "outer");
    const cavity = try out.internTag(gpa, "cavity");
    for (verts, mesh.verts.items) |*v, p| {
        if (!v.used) continue;
        const d = v.disp.scale(thickness / @max(0.45, v.dot));
        const a = p.add(d.scale((off + 1) * 0.5));
        const b = p.add(d.scale((off - 1) * 0.5));
        if (!a.isFinite() or !b.isFinite() or a.eql(b)) return error.ImpossibleOffset;
        v.first = try out.addVert(gpa, a);
        _ = try out.addVert(gpa, b);
    }
    const ids = try gpa.alloc(u32, max_corners);
    defer gpa.free(ids);
    for (mesh.faces.items, normals, 0..) |face, n, fi| {
        if (n.eql(.zero)) continue;
        const corners = mesh.faceCorners(fi);
        const ring = ids[0..corners.len];
        for (ring, corners) |*id, v| id.* = verts[v].first;
        const a = try offsetFace(gpa, &out, ring, face, outer, op_id, true);
        for (ring, 0..) |*id, i| id.* = verts[corners[corners.len - i - 1]].first + 1;
        const b = try offsetFace(gpa, &out, ring, face, cavity, op_id, false);
        if (mesh.hasUvs()) {
            try out.ensureUvs(gpa);
            const uvs = mesh.corner_uvs.items[face.start..][0..face.len];
            @memcpy(out.corner_uvs.items[out.faces.items[a].start..][0..face.len], uvs);
            // Generated walls have no chart; retain the source mapping only on the original side.
        }
        if (unit(out.faceAreaVector(a)).dot(n) <= 1e-4 or unit(out.faceAreaVector(b)).dot(n) >= -1e-4)
            return error.ImpossibleOffset;
        for (corners, 0..) |v, i| {
            const w = corners[(i + 1) % corners.len];
            const dir = mesh.verts.items[w].sub(mesh.verts.items[v]);
            const x = verts[v].first;
            const y = verts[w].first;
            if (dir.dot(out.verts.items[y].sub(out.verts.items[x])) <= 0 or
                dir.dot(out.verts.items[y + 1].sub(out.verts.items[x + 1])) <= 0)
                return error.ImpossibleOffset;
        }
    }
    for (edges.values()) |edge| {
        if (edge.second != none) continue;
        const rim = try out.internTag(gpa, "rim");
        const a = verts[edge.start].first;
        const b = verts[edge.end].first;
        _ = try offsetFace(gpa, &out, &.{ b, a, a + 1, b + 1 }, mesh.faces.items[edge.first], rim, op_id, false);
    }

    var invariants = try fm.Invariants.compute(gpa, &out);
    defer invariants.deinit(gpa);
    if (!invariants.isValidSolid() or invariants.degenerate_faces != 0 or !std.math.isFinite(invariants.signed_volume))
        return error.ImpossibleOffset;
    if (invariants.signed_volume < 0) out.flipWinding();
    var tris: std.ArrayList(fm.Triangulator.Tri) = .empty;
    defer tris.deinit(gpa);
    var triangulator: fm.Triangulator = .empty;
    defer triangulator.deinit(gpa);
    for (out.faces.items, 0..) |_, fi| try tris.appendSlice(gpa, try triangulator.run(gpa, &out, fi));
    if (fm.intersections.intersects(gpa, out.verts.items, tris.items, null) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidGeometry => return error.ImpossibleOffset,
    }) return error.ImpossibleOffset;
    return out;
}

/// Flatten angle-connected charts and pack them into a padded [0,1]² atlas.
/// Charts with overlapping or inverted triangles are split before packing.
pub fn unwrap(gpa: Allocator, mesh: *Mesh, angle_deg: f64, margin: f64) Error!void {
    if (!std.math.isFinite(angle_deg)) return error.InvalidAngle;
    if (!std.math.isFinite(margin)) return error.InvalidMargin;
    if (mesh.faces.items.len == 0) return error.EmptyMesh;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const scratch = arena.allocator();
    const normals = try scratch.alloc(Vec3, mesh.faces.items.len);
    for (normals, 0..) |*n, i| {
        n.* = unit(mesh.faceAreaVector(i));
        if (n.eql(.zero)) return error.InvalidSurface;
    }
    var edges = try collectEdges(scratch, mesh, normals);
    defer edges.deinit(scratch);
    const adjacent = try scratch.alloc(u32, mesh.corners.items.len);
    @memset(adjacent, none);
    const threshold = @cos(fm.math.degToRad(std.math.clamp(angle_deg, 0, 180))) - 1e-12;
    for (edges.values()) |edge| {
        if (!edge.manifold or edge.second == none or normals[edge.first].dot(normals[edge.second]) < threshold) continue;
        adjacent[edge.first_corner] = edge.second;
        adjacent[edge.second_corner] = edge.first;
    }
    const chart_of = try scratch.alloc(u32, mesh.faces.items.len);
    @memset(chart_of, none);
    const projected = try scratch.alloc(uv_chart.UV, mesh.corners.items.len);
    const local = try scratch.alloc(u32, mesh.verts.items.len);
    @memset(local, none);
    var queue: std.ArrayList(u32) = .empty;
    var charts: std.ArrayList(uv_pack.Chart) = .empty;
    var chart_arena = std.heap.ArenaAllocator.init(gpa);
    defer chart_arena.deinit();
    var work: uv_chart.Work = .{ .mesh = mesh, .adjacent = adjacent, .chart_of = chart_of, .local = local, .arena = &chart_arena };
    defer work.triangulator.deinit(gpa);
    for (normals, 0..) |seed, i| {
        if (chart_of[i] != none) continue;
        const id: u32 = @intCast(charts.items.len);
        queue.clearRetainingCapacity();
        try queue.append(scratch, @intCast(i));
        chart_of[i] = id;
        var cursor: usize = 0;
        while (cursor < queue.items.len) : (cursor += 1) {
            const f = mesh.faces.items[queue.items[cursor]];
            for (adjacent[f.start..][0..f.len]) |other| {
                if (other == none or chart_of[other] != none) continue;
                // Bound the total turn independently of the local seam angle so
                // a smooth succession of faces can bend without wrapping a shell.
                if (seed.dot(normals[other]) < 1e-3) continue;
                chart_of[other] = id;
                try queue.append(scratch, other);
            }
        }
        if (try work.flatten(gpa, queue.items, seed, projected)) |size| {
            try charts.append(scratch, .{ .size = size });
        } else {
            for (queue.items) |fi| {
                chart_of[fi] = @intCast(charts.items.len);
                const size = (try work.flatten(gpa, &.{fi}, normals[fi], projected)) orelse return error.InvalidSurface;
                try charts.append(scratch, .{ .size = size });
            }
        }
    }

    const scale = try uv_pack.pack(gpa, charts.items, margin);
    try mesh.ensureUvs(gpa);
    for (mesh.faces.items, chart_of) |f, id| {
        const chart = charts.items[id];
        // All chart bounds are padded; the clamp only handles boundary roundoff.
        for (mesh.corner_uvs.items[f.start..][0..f.len], projected[f.start..][0..f.len]) |*uv, xy| {
            const p = chart.map(xy, scale);
            uv.* = .{ @floatCast(std.math.clamp(p[0], 0, 1)), @floatCast(std.math.clamp(p[1], 0, 1)) };
        }
    }
}

const test_alloc = std.testing.allocator;

test "solidify makes a watertight panel and opens a roof without sealing off the cavity" {
    var panel: Mesh = .empty;
    defer panel.deinit(test_alloc);
    for ([_]Vec3{ .zero, .unit_x, .init(1, 1, 0), .unit_y }) |p| _ = try panel.addVert(test_alloc, p);
    _ = try panel.addFace(test_alloc, &.{ 0, 1, 2, 3 }, 1, null);
    var thick = try solidify(test_alloc, &panel, 0.1, 0, false, 2);
    defer thick.deinit(test_alloc);
    var inv = try fm.Invariants.compute(test_alloc, &thick);
    defer inv.deinit(test_alloc);
    try std.testing.expect(inv.isValidSolid());
    try std.testing.expectApproxEqAbs(0.1, inv.signed_volume, 1e-12);
    try std.testing.expectApproxEqAbs(-0.05, inv.bbox_min[2], 1e-12);
    var box = try @import("primitives.zig").box(test_alloc, 2, 2, 2, 1);
    defer box.deinit(test_alloc);
    var open = try solidify(test_alloc, &box, 0.2, -1, true, 2);
    defer open.deinit(test_alloc);
    var open_inv = try fm.Invariants.compute(test_alloc, &open);
    defer open_inv.deinit(test_alloc);
    try std.testing.expect(open_inv.isValidSolid());
    try std.testing.expectEqual(@as(usize, 1), open_inv.components);
    try std.testing.expectApproxEqAbs(8 - 1.6 * 1.6 * 1.8, open_inv.signed_volume, 1e-10);
    var closed = try solidify(test_alloc, &box, 0.2, -1, false, 2);
    defer closed.deinit(test_alloc);
    var closed_inv = try fm.Invariants.compute(test_alloc, &closed);
    defer closed_inv.deinit(test_alloc);
    try std.testing.expect(closed_inv.isValidSolid());
    try std.testing.expectEqual(@as(usize, 2), closed_inv.components);
    try std.testing.expectApproxEqAbs(8 - 1.6 * 1.6 * 1.6, closed_inv.signed_volume, 1e-10);
    try std.testing.expectError(error.ImpossibleOffset, solidify(test_alloc, &box, 1.1, -1, false, 2));
}

test "UV unwrap shares a coplanar edge and splits a crease without moving topology" {
    var mesh: Mesh = .empty;
    defer mesh.deinit(test_alloc);
    for ([_]Vec3{ .zero, .unit_x, .init(1, 1, 0), .unit_y, .unit_z }) |p| _ = try mesh.addVert(test_alloc, p);
    _ = try mesh.addFace(test_alloc, &.{ 0, 1, 2 }, 1, null);
    _ = try mesh.addFace(test_alloc, &.{ 0, 2, 3 }, 1, null);
    _ = try mesh.addFace(test_alloc, &.{ 1, 0, 4 }, 1, null);
    try unwrap(test_alloc, &mesh, 45, 0.02);
    const uv = mesh.corner_uvs.items;
    try std.testing.expectEqual(uv[0], uv[3]);
    try std.testing.expectEqual(uv[2], uv[4]);
    try std.testing.expect(uv[0].?[0] < uv[7].?[0]);
    try std.testing.expect(uv[2].?[0] + 0.019 < uv[7].?[0]);
    try std.testing.expectEqualSlices(u32, &.{ 0, 1, 2, 0, 2, 3, 1, 0, 4 }, mesh.corners.items);
}

test "UV unwrap develops a curved strip and packs it beside a narrow island" {
    var mesh: Mesh = .empty;
    defer mesh.deinit(test_alloc);
    var p: Vec3 = .zero;
    // The adjacent panels turn by 30° each, but the full strip turns by 60°.
    for (0..4) |i| {
        _ = try mesh.addVert(test_alloc, p);
        _ = try mesh.addVert(test_alloc, p.add(.unit_x));
        const theta = fm.math.degToRad(30 * @as(f64, @floatFromInt(i)));
        p = p.add(.init(0, @cos(theta), @sin(theta)));
    }
    _ = try mesh.addFace(test_alloc, &.{ 0, 1, 3, 2 }, 1, null);
    _ = try mesh.addFace(test_alloc, &.{ 2, 3, 5, 4 }, 1, null);
    _ = try mesh.addFace(test_alloc, &.{ 4, 5, 7, 6 }, 1, null);
    for ([_]Vec3{ .init(5, 0, 0), .init(5.25, 0, 0), .init(5.25, 2, 0), .init(5, 2, 0) }) |v|
        _ = try mesh.addVert(test_alloc, v);
    _ = try mesh.addFace(test_alloc, &.{ 8, 9, 10, 11 }, 1, null);

    try unwrap(test_alloc, &mesh, 40, 0.02);
    const first = mesh.corner_uvs.items[0..16].*;
    for (0..2) |i| {
        try std.testing.expectEqual(first[4 * i + 3], first[4 * i + 4]);
        try std.testing.expectEqual(first[4 * i + 2], first[4 * i + 5]);
    }
    const a: @Vector(2, f32) = first[0].?;
    const along = @as(@Vector(2, f32), first[11].?) - a;
    const across = @as(@Vector(2, f32), first[1].?) - a;
    const span = @sqrt(@reduce(.Add, along * along));
    const width = @sqrt(@reduce(.Add, across * across));
    try std.testing.expectApproxEqAbs(@as(f32, 3), span / width, 1e-5);
    try std.testing.expect(span > 0.95);

    var lo: [2][2]f32 = @splat(@splat(1));
    var hi: [2][2]f32 = @splat(@splat(0));
    for (first, 0..) |maybe_uv, i| {
        const island: usize = if (i < 12) 0 else 1;
        for (maybe_uv.?, 0..) |x, axis| {
            try std.testing.expect(x >= 0 and x <= 1);
            lo[island][axis] = @min(lo[island][axis], x);
            hi[island][axis] = @max(hi[island][axis], x);
        }
    }
    try std.testing.expect(@max(lo[1][0] - hi[0][0], lo[0][0] - hi[1][0], lo[1][1] - hi[0][1], lo[0][1] - hi[1][1]) > 0.019);
    try unwrap(test_alloc, &mesh, 40, 0.02);
    try std.testing.expectEqual(first, mesh.corner_uvs.items[0..16].*);
}
