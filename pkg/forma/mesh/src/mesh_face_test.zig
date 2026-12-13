//! Corner attribute continuity under mesh edits and angle-weighted shading.

const std = @import("std");
const testing = std.testing;
const Mesh = @import("Mesh.zig");
const Vec3 = @import("math.zig").Vec3;
const Uv = Mesh.Uv;

test "corner UVs follow winding and mixed meshes leave untextured corners absent" {
    const gpa = testing.allocator;
    var a: Mesh = .empty;
    defer a.deinit(gpa);
    for ([_]Vec3{ .zero, .unit_x, .unit_y }) |p| _ = try a.addVert(gpa, p);
    _ = try a.addFace(gpa, &.{ 0, 1, 2 }, 0, null);
    var b = try a.clone(gpa);
    defer b.deinit(gpa);
    try a.ensureUvs(gpa);
    @memcpy(a.corner_uvs.items, &[_]?Uv{ .{ 0, 0 }, .{ 1, 0 }, .{ 0, 1 } });
    a.scaleBy(.init(-1, 1, 1));
    try b.appendMesh(gpa, &a);
    _ = try b.addRingFace(gpa, 0, 3, 1, false, 0, null);
    try testing.expectEqualSlices(u32, &.{ 0, 1, 2, 5, 4, 3, 0, 1, 2 }, b.corners.items);
    try testing.expectEqualSlices(?Uv, &.{
        null,
        null,
        null,
        .{ 0, 1 },
        .{ 1, 0 },
        .{ 0, 0 },
        null,
        null,
        null,
    }, b.corner_uvs.items);
}

test "corner normals respect hard angles, weight large faces and leave flat faces sharp" {
    const gpa = testing.allocator;
    var a: Mesh = .empty;
    defer a.deinit(gpa);
    for ([_]Vec3{ .zero, .unit_x, .unit_y, .init(0, 0, 3) }) |p| _ = try a.addVert(gpa, p);
    _ = try a.addFace(gpa, &.{ 0, 1, 2 }, 0, null);
    _ = try a.addFace(gpa, &.{ 1, 0, 3 }, 0, null);
    a.faces.items[0].smooth = .{ .angle_deg = 70, .weighted = true };
    const hard = (try a.computeCornerNormals(gpa)).?;
    defer gpa.free(hard);
    try testing.expect(hard[0].eql(.unit_z));
    a.faces.items[0].smooth.?.angle_deg = 120;
    const weighted = (try a.computeCornerNormals(gpa)).?;
    defer gpa.free(weighted);
    try testing.expectApproxEqAbs(@as(f64, 3 / @sqrt(@as(f64, 10))), weighted[0].y, 1e-10);
    try testing.expect(weighted[4].eql(.unit_y));
    try testing.expect(weighted[2].eql(.unit_z));
}

test "split smooth edge interpolates across coplanar scraps without rounding a hard cap" {
    const gpa = testing.allocator;
    var mesh: Mesh = .empty;
    defer mesh.deinit(gpa);
    const ring = [_][2]f64{
        .{ -1, 1 },
        .{ 0, 0 },
        .{ 0.25, 0 },
        .{ 0.75, 0 },
        .{ 1, 0 },
        .{ 2, 1 },
    };
    const count: u32 = ring.len;
    for ([_]f64{ 0, 1 }) |z| {
        for (ring) |p| _ = try mesh.addVert(gpa, .init(p[0], p[1], z));
    }
    for (0..count) |i| {
        const a: u32 = @intCast(i);
        const b: u32 = @intCast((i + 1) % count);
        _ = try mesh.addFace(gpa, &.{ a, b, b + count, a + count }, 0, null);
    }
    _ = try mesh.addRingFace(gpa, 0, count, 1, true, 0, null);
    _ = try mesh.addRingFace(gpa, count, count, 1, false, 0, null);
    for (mesh.faces.items) |*face| face.smooth = .{ .angle_deg = 60, .weighted = false };

    const normals = (try mesh.computeCornerNormals(gpa)).?;
    defer gpa.free(normals);
    const first = normals[mesh.faces.items[1].start];
    const last = normals[mesh.faces.items[3].start + 1];
    try testing.expect(first.x < -0.3 and last.x > 0.3);
    for (mesh.faces.items[1..4], 1..) |face, fi| {
        for (mesh.faceCorners(fi), normals[face.start..][0..face.len]) |v, normal| {
            const t = ring[v % count][0];
            const expected = first.lerp(last, t).normalized();
            try testing.expectApproxEqAbs(@as(f64, 0), normal.sub(expected).len(), 1e-10);
        }
    }
    for (normals[mesh.faces.items[count + 1].start..]) |normal| {
        try testing.expect(normal.eql(.unit_z));
    }
}
