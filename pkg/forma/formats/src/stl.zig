const std = @import("std");
const common = @import("common.zig");

pub fn encode(gpa: common.Allocator, mesh: *const common.Mesh) common.Error![]u8 {
    try common.validate(mesh);
    var out: common.Bytes = .empty;
    errdefer out.deinit(gpa);
    const title = "Forma binary STL (Z-up; coordinates in meters)";
    try out.appendSlice(gpa, title);
    try out.appendNTimes(gpa, 0, 84 - title.len);
    var triangulator: common.Triangulator = .empty;
    defer triangulator.deinit(gpa);
    var count: u32 = 0;
    for (0..mesh.faces.items.len) |fi| {
        for (try common.faceTriangles(&triangulator, gpa, mesh, fi)) |tri| {
            if (count == std.math.maxInt(u32) or out.items.len > std.math.maxInt(usize) - 50)
                return error.OutputTooLarge;
            const p = try common.narrowTriangle(mesh.verts.items, tri);
            try common.appendVec(&out, gpa, try common.normal(p[0], p[1], p[2]));
            for (p) |v| try common.appendVec(&out, gpa, v);
            try common.appendInt(&out, gpa, u16, 0);
            count += 1;
        }
    }
    std.mem.writeInt(u32, out.items[80..84], count, .little);
    return out.toOwnedSlice(gpa);
}
