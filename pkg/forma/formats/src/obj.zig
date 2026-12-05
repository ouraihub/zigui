const common = @import("common.zig");

pub fn encode(gpa: common.Allocator, mesh: *const common.Mesh) common.Error![]u8 {
    try common.validate(mesh);
    var out: common.Bytes = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "# Forma OBJ (Z-up; coordinates in meters)\n");
    for (mesh.verts.items) |v| try out.print(gpa, "v {d} {d} {d}\n", .{ v.x, v.y, v.z });
    for (0..mesh.faces.items.len) |fi| {
        const corners = mesh.faceCorners(fi);
        _ = try common.polygonNormal(mesh.verts.items, corners);
        for (corners, 0..) |u, i| {
            const v = corners[(i + 1) % corners.len];
            if (mesh.verts.items[u].eql(mesh.verts.items[v])) return error.DegenerateGeometry;
        }
        try out.append(gpa, 'f');
        for (corners) |v| try out.print(gpa, " {d}", .{@as(u64, v) + 1});
        try out.append(gpa, '\n');
    }
    return out.toOwnedSlice(gpa);
}
