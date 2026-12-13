//! Polygon face metadata and geometry on borrowed vertex and corner slices.

const std = @import("std");
const Vec3 = @import("math.zig").Vec3;

/// 标签在本网格标签表里的序号。
pub const TagId = u16;

/// 每个面最多的标签数。
pub const max_tags = 4;

/// Per-face smoothing angle and area weighting.
pub const Smooth = struct { angle_deg: f64, weighted: bool };

/// 一个多边形面。角点存放在 `Mesh.corners[start..][0..len]`，按逆时针（外法线方向）排列。
pub const Face = struct {
    start: u32,
    len: u32,
    /// 拓扑来源编号，同一网格内每个新面唯一。
    lineage: u64,
    /// 生成这个面的操作编号，由调用方分配。
    op_id: u32,
    tag_ids: [max_tags]TagId = @splat(0),
    tag_count: u8 = 0,
    /// `Mesh.materials` 的下标；网格没有材质时为 0 且不引用任何项。
    mat_id: u16 = 0,
    /// A null setting shades this face flat. Per-face storage preserves mixed parts on merge.
    smooth: ?Smooth = null,

    /// 本面的标签序号；只读视图，随面本身失效。
    pub fn tags(self: *const Face) []const TagId {
        return self.tag_ids[0..self.tag_count];
    }

    pub fn hasTag(self: *const Face, id: TagId) bool {
        return std.mem.findScalar(TagId, self.tags(), id) != null;
    }
};

/// The signed area vector of a face, scaled by two.
pub fn faceAreaVector(verts: []const Vec3, fv: []const u32) Vec3 {
    if (fv.len < 3) return Vec3.zero;
    const origin = verts[fv[0]];
    var previous = verts[fv[1]].sub(origin);
    var n = Vec3.zero;
    for (fv[2..]) |vi| {
        const next = verts[vi].sub(origin);
        n = n.add(previous.cross(next));
        previous = next;
    }
    return n;
}

/// The interior angle used for vertex pseudo-normals and shading weights.
pub fn cornerAngle(verts: []const Vec3, fv: []const u32, i: usize, n: Vec3) f64 {
    const p = verts[fv[i]];
    const a = verts[fv[(i + fv.len - 1) % fv.len]].sub(p).normalized();
    const b = verts[fv[(i + 1) % fv.len]].sub(p).normalized();
    const angle = std.math.acos(std.math.clamp(a.dot(b), -1, 1));
    return if (a.cross(b).dot(n) > 0) 2 * std.math.pi - angle else angle;
}
