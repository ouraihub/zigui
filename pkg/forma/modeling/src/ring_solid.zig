//! Close a stack of equally sized, counterclockwise XY rings ordered by elevation.
const std = @import("std");
const Mesh = @import("zigui_forma_mesh").Mesh;
const Allocator = std.mem.Allocator;

pub fn reserve(gpa: Allocator, mesh: *Mesh, rings: usize, segs: usize) Mesh.Error!void {
    if (rings > std.math.maxInt(u32) / 4 / segs) return error.MeshTooLarge;
    const sides = (rings - 1) * segs;
    try mesh.reserve(gpa, rings * segs, sides + 2, sides * 4 + 2 * segs);
}

pub fn close(gpa: Allocator, mesh: *Mesh, segs: usize, op_id: u32, side_name: []const u8) Mesh.Error!void {
    const n: u32 = @intCast(segs);
    const last: u32 = @intCast(mesh.verts.items.len - segs);
    const side = try mesh.internTag(gpa, side_name);
    var base: u32 = 0;
    while (base < last) : (base += n) {
        for (0..n) |i_| {
            const i: u32 = @intCast(i_);
            const j = (i + 1) % n;
            _ = try mesh.addFace(gpa, &.{ base + i, base + j, base + n + j, base + n + i }, op_id, side);
        }
    }
    _ = try mesh.addRingFace(gpa, 0, segs, 1, true, op_id, try mesh.internTag(gpa, "bottom"));
    _ = try mesh.addRingFace(gpa, last, segs, 1, false, op_id, try mesh.internTag(gpa, "top"));
}
