//! 多边形网格：f64 顶点、扁平存储的多边形面、每个面带语义标签。
//!
//! 不变量：每个面至少 1 个角点；所有角点索引都小于 `verts.items.len`；
//! 每个面最多 `max_tags` 个互不相同的标签。
//! 不持有分配器：需要分配的方法都显式接收 `gpa`，`deinit` 用同一个分配器释放。

const std = @import("std");
const math = @import("math.zig");

pub const Material = @import("Material.zig");

const Allocator = std.mem.Allocator;
const Vec3 = math.Vec3;
const Mesh = @This();

/// 标签在本网格标签表里的序号。
pub const TagId = u16;

/// 每个面最多的标签数。
pub const max_tags = 4;

pub const Uv = [2]f32;
pub const Smooth = struct { angle_deg: f64, weighted: bool };

pub const Error = error{
    /// 角点引用了不存在的顶点。
    InvalidVertexIndex,
    /// 面没有角点。
    EmptyFace,
    /// 单个面的标签超过 `max_tags`。
    TooManyTags,
    /// 顶点、角点或标签数超出索引类型范围。
    MeshTooLarge,
} || Allocator.Error;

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

const Span = struct { start: u32, len: u32 };

/// 顶点坐标。可读；写入只经本类型的方法。
verts: std.ArrayList(Vec3) = .empty,
/// 面列表。可读；写入只经本类型的方法。
faces: std.ArrayList(Face) = .empty,
/// 内部字段：所有面的角点索引，按面顺序首尾相接。
corners: std.ArrayList(u32) = .empty,
/// Empty, or one entry per corner; null entries belong to faces without a UV chart.
corner_uvs: std.ArrayList(?Uv) = .empty,
/// 内部字段：标签名文本，标签表各项的字节首尾相接。
tag_bytes: std.ArrayList(u8) = .empty,
/// 内部字段：标签表，第 i 项是 `TagId` i 在 `tag_bytes` 里的位置。
tag_spans: std.ArrayList(Span) = .empty,
/// 材质表。可读；写入只经 `addMaterial` / `assignMaterial` / `appendMesh`。材质名归网格所有。
materials: std.ArrayList(Material) = .empty,
/// 内部字段：下一个面的 `lineage`。
next_lineage: u64 = 1,

pub const empty: Mesh = .{};

pub fn deinit(self: *Mesh, gpa: Allocator) void {
    self.verts.deinit(gpa);
    self.faces.deinit(gpa);
    self.corners.deinit(gpa);
    self.corner_uvs.deinit(gpa);
    self.tag_bytes.deinit(gpa);
    self.tag_spans.deinit(gpa);
    for (self.materials.items) |m| gpa.free(m.name);
    self.materials.deinit(gpa);
    self.* = undefined;
}

/// 深拷贝。结果由调用方用 `deinit` 释放。
pub fn clone(self: *const Mesh, gpa: Allocator) Allocator.Error!Mesh {
    var out = try self.cloneTables(gpa);
    errdefer out.deinit(gpa);
    out.verts = try self.verts.clone(gpa);
    out.faces = try self.faces.clone(gpa);
    out.corners = try self.corners.clone(gpa);
    out.corner_uvs = try self.corner_uvs.clone(gpa);
    return out;
}

/// Copies face metadata tables but no geometry so a modifier can rebuild topology.
pub fn cloneTables(self: *const Mesh, gpa: Allocator) Allocator.Error!Mesh {
    var out: Mesh = .{ .next_lineage = self.next_lineage };
    errdefer out.deinit(gpa);
    out.tag_bytes = try self.tag_bytes.clone(gpa);
    out.tag_spans = try self.tag_spans.clone(gpa);
    try out.materials.ensureTotalCapacity(gpa, self.materials.items.len);
    for (self.materials.items) |m| {
        var copy = m;
        copy.name = try gpa.dupe(u8, m.name);
        out.materials.appendAssumeCapacity(copy);
    }
    return out;
}

/// 全部顶点（含未被面引用的）的包围盒；没有顶点时无效。
pub fn aabb(self: *const Mesh) math.Aabb {
    var bb = math.Aabb.empty();
    for (self.verts.items) |v| bb.include(v);
    return bb;
}

/// 已有相等材质时返回其下标，否则复制名称后追加。
pub fn addMaterial(self: *Mesh, gpa: Allocator, mat: Material) Error!u16 {
    for (self.materials.items, 0..) |m, i| if (m.eql(mat)) return @intCast(i);
    if (self.materials.items.len > std.math.maxInt(u16)) return error.MeshTooLarge;
    try self.materials.ensureUnusedCapacity(gpa, 1);
    var owned = mat;
    owned.name = try gpa.dupe(u8, mat.name);
    self.materials.appendAssumeCapacity(owned);
    return @intCast(self.materials.items.len - 1);
}

/// 把材质赋给所有面，或只赋给带 `tag` 标签的面。按标签赋值且网格还没有材质时，
/// 先放入默认材质，让其余面仍指向默认材质。
pub fn assignMaterial(self: *Mesh, gpa: Allocator, mat: Material, tag: ?[]const u8) Error!void {
    if (tag != null and self.materials.items.len == 0) _ = try self.addMaterial(gpa, .default);
    const id = try self.addMaterial(gpa, mat);
    const filter: ?TagId = if (tag) |t| self.findTag(t) orelse return else null;
    for (self.faces.items) |*f| {
        if (filter == null or f.hasTag(filter.?)) f.mat_id = id;
    }
}

/// 标签名对应的序号；不存在时为 null。
pub fn findTag(self: *const Mesh, name: []const u8) ?TagId {
    for (self.tag_spans.items, 0..) |s, i| {
        if (std.mem.eql(u8, self.tag_bytes.items[s.start..][0..s.len], name)) return @intCast(i);
    }
    return null;
}

/// 把 `other` 的顶点、面、标签和材质追加进来（不做布尔运算）。追加的面分配新的 lineage。
/// 失败时本网格可能多出未被引用的标签或材质项，几何不变；调用方应丢弃该网格。
pub fn appendMesh(self: *Mesh, gpa: Allocator, other: *const Mesh) Error!void {
    if (std.math.maxInt(u32) - self.verts.items.len < other.verts.items.len)
        return error.MeshTooLarge;
    try self.checkCornerRoom(other.corners.items.len);
    if (std.math.maxInt(u32) - self.faces.items.len < other.faces.items.len)
        return error.MeshTooLarge;
    try self.reserve(gpa, other.verts.items.len, other.faces.items.len, other.corners.items.len);
    const copy_uvs = self.hasUvs() or other.hasUvs();
    if (copy_uvs) try self.corner_uvs.ensureTotalCapacity(gpa, self.corners.items.len + other.corners.items.len);

    const tag_map = try gpa.alloc(TagId, other.tagCount());
    defer gpa.free(tag_map);
    for (tag_map, 0..) |*t, i| t.* = try self.internTag(gpa, other.tagName(@intCast(i)));
    const mat_map = try gpa.alloc(u16, other.materials.items.len);
    defer gpa.free(mat_map);
    if (mat_map.len > 0 and self.materials.items.len == 0 and self.faces.items.len > 0)
        _ = try self.addMaterial(gpa, .default);
    for (mat_map, other.materials.items) |*m, mat| m.* = try self.addMaterial(gpa, mat);

    const v_off: u32 = @intCast(self.verts.items.len);
    const c_off: u32 = @intCast(self.corners.items.len);
    self.verts.appendSliceAssumeCapacity(other.verts.items);
    if (copy_uvs) {
        if (!self.hasUvs()) self.corner_uvs.appendNTimesAssumeCapacity(null, c_off);
        if (other.hasUvs()) {
            self.corner_uvs.appendSliceAssumeCapacity(other.corner_uvs.items);
        } else {
            self.corner_uvs.appendNTimesAssumeCapacity(null, other.corners.items.len);
        }
    }
    for (other.corners.items) |c| self.corners.appendAssumeCapacity(c + v_off);
    for (other.faces.items) |src| {
        var f = src;
        f.start += c_off;
        f.lineage = self.next_lineage;
        self.next_lineage += 1;
        for (f.tag_ids[0..f.tag_count]) |*t| t.* = tag_map[t.*];
        if (mat_map.len > 0) f.mat_id = if (src.mat_id < mat_map.len) mat_map[src.mat_id] else 0;
        self.faces.appendAssumeCapacity(f);
    }
}

/// 预留容量，之后的 `addVert` / `addFace` / `addRingFace` 在预留范围内不再分配。
pub fn reserve(
    self: *Mesh,
    gpa: Allocator,
    verts: usize,
    faces: usize,
    corners: usize,
) Allocator.Error!void {
    try self.verts.ensureUnusedCapacity(gpa, verts);
    try self.faces.ensureUnusedCapacity(gpa, faces);
    try self.corners.ensureUnusedCapacity(gpa, corners);
    if (self.hasUvs()) try self.corner_uvs.ensureUnusedCapacity(gpa, corners);
}

/// 第 `fi` 个面的角点顶点索引；只读视图，网格下一次增删面或角点后失效。
pub fn faceCorners(self: *const Mesh, fi: usize) []const u32 {
    const f = self.faces.items[fi];
    return self.corners.items[f.start..][0..f.len];
}

pub fn hasUvs(self: *const Mesh) bool {
    return self.corner_uvs.items.len != 0;
}

pub fn ensureUvs(self: *Mesh, gpa: Allocator) Allocator.Error!void {
    if (!self.hasUvs()) try self.corner_uvs.appendNTimes(gpa, null, self.corners.items.len);
}

pub fn addVert(self: *Mesh, gpa: Allocator, p: Vec3) Error!u32 {
    if (self.verts.items.len >= std.math.maxInt(u32)) return error.MeshTooLarge;
    const idx: u32 = @intCast(self.verts.items.len);
    try self.verts.append(gpa, p);
    return idx;
}

/// 追加一个面，返回面序号。失败时网格不变。
pub fn addFace(self: *Mesh, gpa: Allocator, verts: []const u32, op_id: u32, tag: ?TagId) Error!u32 {
    if (verts.len == 0) return error.EmptyFace;
    for (verts) |v| if (v >= self.verts.items.len) return error.InvalidVertexIndex;
    try self.checkCornerRoom(verts.len);
    try self.corners.ensureUnusedCapacity(gpa, verts.len);
    if (self.hasUvs()) try self.corner_uvs.ensureUnusedCapacity(gpa, verts.len);
    try self.faces.ensureUnusedCapacity(gpa, 1);
    const start: u32 = @intCast(self.corners.items.len);
    self.corners.appendSliceAssumeCapacity(verts);
    return self.commitFace(start, @intCast(verts.len), op_id, tag);
}

/// 追加角点为 `first, first+stride, …` 共 `count` 个顶点的面，`reversed` 时倒序。
/// 用于基本体端面，不需要临时数组。失败时网格不变。
pub fn addRingFace(
    self: *Mesh,
    gpa: Allocator,
    first: u32,
    count: usize,
    stride: u32,
    reversed: bool,
    op_id: u32,
    tag: ?TagId,
) Error!u32 {
    if (count == 0) return error.EmptyFace;
    const last = @as(u64, first) + @as(u64, count - 1) * stride;
    if (last >= self.verts.items.len) return error.InvalidVertexIndex;
    try self.checkCornerRoom(count);
    try self.corners.ensureUnusedCapacity(gpa, count);
    if (self.hasUvs()) try self.corner_uvs.ensureUnusedCapacity(gpa, count);
    try self.faces.ensureUnusedCapacity(gpa, 1);
    const start: u32 = @intCast(self.corners.items.len);
    for (0..count) |k| {
        const step: u64 = if (reversed) count - 1 - k else k;
        self.corners.appendAssumeCapacity(@intCast(first + step * stride));
    }
    return self.commitFace(start, @intCast(count), op_id, tag);
}

fn checkCornerRoom(self: *const Mesh, extra: usize) Error!void {
    if (std.math.maxInt(u32) - self.corners.items.len < extra) return error.MeshTooLarge;
    if (self.faces.items.len >= std.math.maxInt(u32)) return error.MeshTooLarge;
}

/// 调用前已为一个面和它的角点预留容量。
fn commitFace(self: *Mesh, start: u32, len: u32, op_id: u32, tag: ?TagId) u32 {
    var f: Face = .{ .start = start, .len = len, .lineage = self.next_lineage, .op_id = op_id };
    if (self.hasUvs()) self.corner_uvs.appendNTimesAssumeCapacity(null, len);
    if (tag) |t| {
        std.debug.assert(t < self.tag_spans.items.len);
        f.tag_ids[0] = t;
        f.tag_count = 1;
    }
    self.next_lineage += 1;
    const idx: u32 = @intCast(self.faces.items.len);
    self.faces.appendAssumeCapacity(f);
    return idx;
}

/// 返回标签名对应的序号，没有就新建。
pub fn internTag(self: *Mesh, gpa: Allocator, name: []const u8) Error!TagId {
    for (self.tag_spans.items, 0..) |s, i| {
        if (std.mem.eql(u8, self.tag_bytes.items[s.start..][0..s.len], name)) return @intCast(i);
    }
    if (self.tag_spans.items.len > std.math.maxInt(TagId)) return error.MeshTooLarge;
    if (std.math.maxInt(u32) - self.tag_bytes.items.len < name.len) return error.MeshTooLarge;
    const start: u32 = @intCast(self.tag_bytes.items.len);
    try self.tag_spans.ensureUnusedCapacity(gpa, 1);
    try self.tag_bytes.appendSlice(gpa, name);
    self.tag_spans.appendAssumeCapacity(.{ .start = start, .len = @intCast(name.len) });
    return @intCast(self.tag_spans.items.len - 1);
}

/// 标签表的项数。
pub fn tagCount(self: *const Mesh) usize {
    return self.tag_spans.items.len;
}

/// 标签名；借用网格内部文本，下一次 `internTag` 或 `deinit` 后失效。
pub fn tagName(self: *const Mesh, id: TagId) []const u8 {
    const s = self.tag_spans.items[id];
    return self.tag_bytes.items[s.start..][0..s.len];
}

/// 给面加标签；已有同名标签时不变。
pub fn addFaceTag(self: *Mesh, fi: usize, id: TagId) Error!void {
    std.debug.assert(id < self.tag_spans.items.len);
    const f = &self.faces.items[fi];
    if (f.hasTag(id)) return;
    if (f.tag_count == max_tags) return error.TooManyTags;
    f.tag_ids[f.tag_count] = id;
    f.tag_count += 1;
}

/// 翻转所有面的环绕方向（法线反向）。
pub fn flipWinding(self: *Mesh) void {
    for (self.faces.items) |f| {
        std.mem.reverse(u32, self.corners.items[f.start..][0..f.len]);
        if (self.hasUvs()) std.mem.reverse(?Uv, self.corner_uvs.items[f.start..][0..f.len]);
    }
}

pub fn translate(self: *Mesh, delta: Vec3) void {
    for (self.verts.items) |*v| v.* = v.add(delta);
}

/// 逐轴缩放；奇数个负轴时翻转环绕方向，保持法线朝外。
pub fn scaleBy(self: *Mesh, s: Vec3) void {
    for (self.verts.items) |*v| v.* = .{ .x = v.x * s.x, .y = v.y * s.y, .z = v.z * s.z };
    if (s.x * s.y * s.z < 0) self.flipWinding();
}

/// 依次绕 X、Y、Z 轴旋转（角度制）。
pub fn rotateDeg(self: *Mesh, rx: f64, ry: f64, rz: f64) void {
    for (self.verts.items) |*v| v.* = v.rotateEulerXyzDeg(rx, ry, rz);
}

/// The signed area vector of a face, scaled by two.
pub fn faceAreaVector(self: *const Mesh, fi: usize) Vec3 {
    const fv = self.faceCorners(fi);
    if (fv.len < 3) return Vec3.zero;
    const origin = self.verts.items[fv[0]];
    var previous = self.verts.items[fv[1]].sub(origin);
    var n = Vec3.zero;
    for (fv[2..]) |vi| {
        const next = self.verts.items[vi].sub(origin);
        n = n.add(previous.cross(next));
        previous = next;
    }
    return n;
}

pub fn faceNormal(self: *const Mesh, fi: usize) Vec3 {
    return self.faceAreaVector(fi).normalized();
}

/// The interior angle used for vertex pseudo-normals and shading weights.
pub fn cornerAngle(self: *const Mesh, fi: usize, i: usize, n: Vec3) f64 {
    const fv = self.faceCorners(fi);
    const p = self.verts.items[fv[i]];
    const a = self.verts.items[fv[(i + fv.len - 1) % fv.len]].sub(p).normalized();
    const b = self.verts.items[fv[(i + 1) % fv.len]].sub(p).normalized();
    const angle = std.math.acos(std.math.clamp(a.dot(b), -1, 1));
    return if (a.cross(b).dot(n) > 0) 2 * std.math.pi - angle else angle;
}

/// Caller-owned normals aligned with `corners`; null means all faces use geometric normals.
pub fn computeCornerNormals(self: *const Mesh, gpa: Allocator) Allocator.Error!?[]Vec3 {
    for (self.faces.items) |f| {
        if (f.smooth != null) break;
    } else return null;
    const Incident = struct { next: u32, normal: Vec3, angle: f64, area: f64 };
    const missing = std.math.maxInt(u32);
    const heads = try gpa.alloc(u32, self.verts.items.len);
    defer gpa.free(heads);
    @memset(heads, missing);
    const links = try gpa.alloc(Incident, self.corners.items.len);
    defer gpa.free(links);
    for (self.faces.items, 0..) |f, fi| {
        const a = self.faceAreaVector(fi);
        const area = a.len();
        const n = if (area > 0 and std.math.isFinite(area)) a.div(area) else Vec3.zero;
        for (self.faceCorners(fi), 0..) |v, i| {
            const c: u32 = f.start + @as(u32, @intCast(i));
            links[c] = .{ .next = heads[v], .normal = n, .angle = self.cornerAngle(fi, i, n), .area = area };
            heads[v] = c;
        }
    }
    const out = try gpa.alloc(Vec3, self.corners.items.len);
    for (self.faces.items) |f| {
        const sm = f.smooth orelse {
            @memset(out[f.start..][0..f.len], links[f.start].normal);
            continue;
        };
        const threshold = @cos(math.degToRad(std.math.clamp(sm.angle_deg, 0, 180))) - 1e-12;
        for (self.corners.items[f.start..][0..f.len], f.start..) |v, c| {
            const n = links[c].normal;
            var sum = Vec3.zero;
            var j = heads[v];
            while (j != missing) : (j = links[j].next) {
                const other = links[j];
                if (n.dot(other.normal) < threshold or other.normal.eql(.zero)) continue;
                sum = sum.add(other.normal.scale(other.angle * if (sm.weighted) other.area else 1));
            }
            const len = sum.len();
            out[c] = if (len > 0 and std.math.isFinite(len)) sum.div(len) else n;
        }
    }
    return out;
}

const testing = std.testing;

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
    try testing.expectEqualSlices(?Uv, &.{ null, null, null, .{ 0, 1 }, .{ 1, 0 }, .{ 0, 0 }, null, null, null }, b.corner_uvs.items);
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

test "addFace rejects bad input and leaves the mesh unchanged" {
    const gpa = testing.allocator;
    var m: Mesh = .empty;
    defer m.deinit(gpa);
    _ = try m.addVert(gpa, Vec3.zero);
    _ = try m.addVert(gpa, Vec3.unit_x);
    try testing.expectError(error.InvalidVertexIndex, m.addFace(gpa, &.{ 0, 1, 2 }, 0, null));
    try testing.expectError(error.EmptyFace, m.addFace(gpa, &.{}, 0, null));
    try testing.expectError(error.InvalidVertexIndex, m.addRingFace(gpa, 0, 3, 1, false, 0, null));
    try testing.expectEqual(@as(usize, 0), m.faces.items.len);
    try testing.expectEqual(@as(usize, 0), m.corners.items.len);
}

test "internTag deduplicates names and faces cap their tag count" {
    const gpa = testing.allocator;
    var m: Mesh = .empty;
    defer m.deinit(gpa);
    const a = try m.internTag(gpa, "top");
    const b = try m.internTag(gpa, "side");
    try testing.expectEqual(a, try m.internTag(gpa, "top"));
    try testing.expectEqualStrings("side", m.tagName(b));
    try testing.expectEqual(@as(usize, 2), m.tagCount());

    _ = try m.addVert(gpa, Vec3.zero);
    const fi = try m.addFace(gpa, &.{0}, 0, a);
    try m.addFaceTag(fi, a);
    try testing.expectEqual(@as(usize, 1), m.faces.items[fi].tags().len);
    try m.addFaceTag(fi, b);
    try m.addFaceTag(fi, try m.internTag(gpa, "c"));
    try m.addFaceTag(fi, try m.internTag(gpa, "d"));
    try testing.expectError(error.TooManyTags, m.addFaceTag(fi, try m.internTag(gpa, "e")));
}

test "addRingFace emits strided and reversed corners" {
    const gpa = testing.allocator;
    var m: Mesh = .empty;
    defer m.deinit(gpa);
    for (0..6) |_| _ = try m.addVert(gpa, Vec3.zero);
    const f0 = try m.addRingFace(gpa, 0, 3, 2, true, 7, null);
    const f1 = try m.addRingFace(gpa, 1, 3, 2, false, 7, null);
    try testing.expectEqualSlices(u32, &.{ 4, 2, 0 }, m.faceCorners(f0));
    try testing.expectEqualSlices(u32, &.{ 1, 3, 5 }, m.faceCorners(f1));
    try testing.expect(m.faces.items[f0].lineage != m.faces.items[f1].lineage);
}

test "negative scale on one axis flips winding, on two axes keeps it" {
    const gpa = testing.allocator;
    var m: Mesh = .empty;
    defer m.deinit(gpa);
    for (0..3) |_| _ = try m.addVert(gpa, Vec3.zero);
    const fi = try m.addFace(gpa, &.{ 0, 1, 2 }, 0, null);
    m.scaleBy(Vec3.init(-1, 1, 1));
    try testing.expectEqualSlices(u32, &.{ 2, 1, 0 }, m.faceCorners(fi));
    m.scaleBy(Vec3.init(-1, -1, 1));
    try testing.expectEqualSlices(u32, &.{ 2, 1, 0 }, m.faceCorners(fi));
}

test "clone is independent of the original" {
    const gpa = testing.allocator;
    var m: Mesh = .empty;
    defer m.deinit(gpa);
    _ = try m.addVert(gpa, Vec3.unit_x);
    _ = try m.addFace(gpa, &.{0}, 0, try m.internTag(gpa, "top"));
    var c = try m.clone(gpa);
    defer c.deinit(gpa);
    m.translate(Vec3.unit_y);
    _ = try m.internTag(gpa, "other");
    try testing.expect(c.verts.items[0].eql(Vec3.unit_x));
    try testing.expectEqual(@as(usize, 1), c.tagCount());
    try testing.expectEqualStrings("top", c.tagName(c.faces.items[0].tags()[0]));
}

fn buildTagged(gpa: Allocator) !void {
    var m: Mesh = .empty;
    defer m.deinit(gpa);
    for (0..4) |_| _ = try m.addVert(gpa, Vec3.zero);
    const t = try m.internTag(gpa, "side");
    _ = try m.addFace(gpa, &.{ 0, 1, 2, 3 }, 0, t);
    _ = try m.addRingFace(gpa, 0, 4, 1, true, 0, t);
    try m.ensureUvs(gpa);
    m.corner_uvs.items[0] = .{ 0.25, 0.5 };
    _ = try m.addRingFace(gpa, 0, 4, 1, false, 0, t);
    var c = try m.clone(gpa);
    c.deinit(gpa);
}

test "every allocation failure is reported and leaks nothing" {
    try testing.checkAllAllocationFailures(testing.allocator, buildTagged, .{});
}
