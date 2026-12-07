const common = @import("common.zig");
const std = @import("std");

pub fn encode(gpa: common.Allocator, mesh: *const common.Mesh) common.Error![]u8 {
    try common.validate(mesh);
    const has_uvs = mesh.hasUvs();
    if (has_uvs and mesh.corner_uvs.items.len != mesh.corners.items.len) return error.InvalidTopology;
    const normals = try mesh.computeCornerNormals(gpa);
    defer if (normals) |n| gpa.free(n);
    var out: common.Bytes = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "# Forma OBJ (Z-up; coordinates in meters)\n");
    for (mesh.verts.items) |v| try out.print(gpa, "v {d} {d} {d}\n", .{ v.x, v.y, v.z });
    for (mesh.corner_uvs.items) |uv| {
        const xy = uv orelse common.Mesh.Uv{ 0, 0 };
        for (xy) |x| if (!std.math.isFinite(x)) return error.NonFiniteGeometry;
        try out.print(gpa, "vt {d} {d}\n", .{ xy[0], xy[1] });
    }
    var norm_index: u64 = 1;
    for (0..mesh.faces.items.len) |fi| {
        const f = mesh.faces.items[fi];
        const corners = mesh.faceCorners(fi);
        const flat = try common.polygonNormal(mesh.verts.items, corners);
        for (corners, 0..) |u, i| {
            const v = corners[(i + 1) % corners.len];
            if (mesh.verts.items[u].eql(mesh.verts.items[v])) return error.DegenerateGeometry;
        }
        if (f.smooth != null) {
            for (normals.?[f.start..][0..f.len]) |cn| {
                const n = if (cn.eql(.zero)) flat else cn;
                try out.print(gpa, "vn {d} {d} {d}\n", .{ n.x, n.y, n.z });
            }
        } else {
            try out.print(gpa, "vn {d} {d} {d}\n", .{ flat.x, flat.y, flat.z });
        }
        try out.append(gpa, 'f');
        const textured = has_uvs and for (mesh.corner_uvs.items[f.start..][0..f.len]) |uv| {
            if (uv != null) break true;
        } else false;
        for (corners, f.start.., 0..) |v, c, i| {
            const vn = norm_index + (if (f.smooth != null) i else 0);
            if (textured) {
                try out.print(gpa, " {d}/{d}/{d}", .{ @as(u64, v) + 1, @as(u64, c) + 1, vn });
            } else {
                try out.print(gpa, " {d}//{d}", .{ @as(u64, v) + 1, vn });
            }
        }
        norm_index += if (f.smooth != null) f.len else 1;
        try out.append(gpa, '\n');
    }
    return out.toOwnedSlice(gpa);
}

test "OBJ keeps UV seams separate and uses one normal index for each flat face" {
    const gpa = std.testing.allocator;
    var mesh: common.Mesh = .empty;
    defer mesh.deinit(gpa);
    for ([_]common.Vec3{ .zero, .unit_x, .unit_y, .unit_z }) |v| _ = try mesh.addVert(gpa, v);
    _ = try mesh.addFace(gpa, &.{ 0, 1, 2 }, 0, null);
    _ = try mesh.addFace(gpa, &.{ 1, 0, 3 }, 0, null);
    try mesh.ensureUvs(gpa);
    for (mesh.corner_uvs.items, 0..) |*uv, i| uv.* = .{ @as(f32, @floatFromInt(i)) / 8, 0.5 };
    mesh.faces.items[1].smooth = .{ .angle_deg = 120, .weighted = true };
    const bytes = try encode(gpa, &mesh);
    defer gpa.free(bytes);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "vt 0.5 0.5\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "f 1/1/1 2/2/1 3/3/1\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "f 2/4/2 1/5/3 4/6/4\n") != null);
}
