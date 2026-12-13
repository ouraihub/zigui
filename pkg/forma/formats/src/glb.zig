const std = @import("std");
const common = @import("common.zig");
const Allocator = common.Allocator;
const Mesh = common.Mesh;
const Vec3 = common.Vec3;
const Bytes = common.Bytes;
const appendInt = common.appendInt;

pub const Part = struct { name: []const u8, mesh: *const Mesh, translation: Vec3 = .zero };

const Group = struct {
    bytes: Bytes = .empty,
    bounds: common.forma_mesh.Aabb = .empty(),
};
const Primitive = struct {
    attributes: struct { POSITION: usize, NORMAL: usize, TEXCOORD_0: usize },
    material: ?usize,
};
const View = struct {
    buffer: u32 = 0,
    byteOffset: usize,
    byteLength: usize,
    byteStride: u32,
    target: u32 = 34962,
};
const Accessor = struct {
    bufferView: usize,
    byteOffset: u32 = 0,
    componentType: u32 = 5126,
    count: usize,
    type: []const u8 = "VEC3",
    min: ?[3]f64 = null,
    max: ?[3]f64 = null,
};
const Material = struct {
    name: []const u8,
    pbrMetallicRoughness: struct {
        baseColorFactor: [4]f32,
        metallicFactor: f32,
        roughnessFactor: f32,
    },
    alphaMode: ?[]const u8,
};
const Node = struct { mesh: usize, name: ?[]const u8, translation: ?[3]f64 };
const Object = struct { primitives: []const Primitive };
const Scene = struct {
    groups: std.ArrayList(Group) = .empty,
    views: std.ArrayList(View) = .empty,
    accessors: std.ArrayList(Accessor) = .empty,
    materials: std.ArrayList(Material) = .empty,
    bin_len: usize = 0,

    fn deinit(self: *Scene, gpa: Allocator) void {
        for (self.groups.items) |*group| group.bytes.deinit(gpa);
        self.groups.deinit(gpa);
        self.views.deinit(gpa);
        self.accessors.deinit(gpa);
        self.materials.deinit(gpa);
    }

    fn addMesh(self: *Scene, gpa: Allocator, mesh: *const Mesh) common.Error!Object {
        try common.validate(mesh);
        const has_uvs = mesh.hasUvs();
        if (has_uvs and mesh.corner_uvs.items.len != mesh.corners.items.len) return error.InvalidTopology;
        const has_materials = mesh.materials.items.len != 0;
        const mat_offset = self.materials.items.len;
        for (mesh.materials.items) |mat| {
            if (!std.unicode.utf8ValidateSlice(mat.name)) return error.InvalidMaterial;
            for (mat.color ++ [2]f32{ mat.metallic, mat.roughness }) |x|
                if (!(x >= 0 and x <= 1)) return error.InvalidMaterial;
            try self.materials.append(gpa, .{
                .name = mat.name,
                .pbrMetallicRoughness = .{
                    .baseColorFactor = mat.color,
                    .metallicFactor = mat.metallic,
                    .roughnessFactor = mat.roughness,
                },
                .alphaMode = if (mat.color[3] < 1) "BLEND" else null,
            });
        }
        const mat_count = @max(1, mesh.materials.items.len);
        const groups = try self.groups.addManyAsSlice(gpa, mat_count);
        @memset(groups, .{});
        const normals = try mesh.computeCornerNormals(gpa);
        defer if (normals) |n| gpa.free(n);
        var triangulator: common.Triangulator = .empty;
        defer triangulator.deinit(gpa);
        var corner_index: std.AutoHashMapUnmanaged(u32, usize) = .empty;
        defer corner_index.deinit(gpa);
        var bin_end = self.bin_len;
        for (mesh.faces.items, 0..) |face, fi| {
            const id = face.mat_id;
            if (id >= mat_count) return error.InvalidMaterial;
            const face_uvs: []const ?Mesh.Uv = if (has_uvs) mesh.corner_uvs.items[face.start..][0..face.len] else &.{};
            const group = &groups[id];
            const stride: u32 = 32;
            const corners = mesh.faceCorners(fi);
            const attrs = face.smooth != null or has_uvs;
            if (attrs and corners.len > 16) {
                corner_index.clearRetainingCapacity();
                for (corners, face.start..) |vi, c| {
                    const entry = try corner_index.getOrPut(gpa, vi);
                    if (entry.found_existing) return error.InvalidTopology;
                    entry.value_ptr.* = c;
                }
            }
            for (try common.faceTriangles(&triangulator, gpa, mesh, fi)) |tri| {
                const p = try common.narrowTriangle(mesh.verts.items, tri);
                const n = try common.normal(p[0], p[1], p[2]);
                if (std.math.maxInt(u32) - bin_end < 3 * stride) return error.OutputTooLarge;
                bin_end += 3 * stride;
                for (p, tri) |v, vi| {
                    const pos = yUp(v);
                    group.bounds.include(pos);
                    try common.appendVec(&group.bytes, gpa, pos);
                    const c = if (!attrs) 0 else if (corners.len > 16)
                        corner_index.get(vi).?
                    else
                        face.start + std.mem.findScalar(u32, corners, vi).?;
                    const cn = if (face.smooth != null) normals.?[c] else n;
                    try common.appendVec(&group.bytes, gpa, yUp(if (cn.eql(.zero)) n else cn));
                    const uv = (if (has_uvs) face_uvs[c - face.start] else null) orelse triplanar(v, n);
                    for (uv) |x| {
                        if (!std.math.isFinite(x)) return error.NonFiniteGeometry;
                        try appendInt(&group.bytes, gpa, u32, @bitCast(x));
                    }
                }
            }
        }
        var primitives: std.ArrayList(Primitive) = .empty;
        errdefer primitives.deinit(gpa);
        for (groups, 0..) |group, id| {
            const size = group.bytes.items.len;
            if (size == 0) continue;
            const stride: u32 = 32;
            const view = self.views.items.len;
            const accessor = self.accessors.items.len;
            try primitives.append(gpa, .{
                .attributes = .{ .POSITION = accessor, .NORMAL = accessor + 1, .TEXCOORD_0 = accessor + 2 },
                .material = if (has_materials) mat_offset + id else null,
            });
            try self.views.append(gpa, .{ .byteOffset = self.bin_len, .byteLength = size, .byteStride = stride });
            try self.accessors.appendSlice(gpa, &.{
                .{
                    .bufferView = view,
                    .count = size / stride,
                    .min = group.bounds.min.toArray(),
                    .max = group.bounds.max.toArray(),
                },
                .{ .bufferView = view, .byteOffset = 12, .count = size / stride },
            });
            try self.accessors.append(gpa, .{ .bufferView = view, .byteOffset = 24, .count = size / stride, .type = "VEC2" });
            self.bin_len += size;
        }
        return .{ .primitives = try primitives.toOwnedSlice(gpa) };
    }
};

pub fn encode(gpa: Allocator, mesh: *const Mesh) common.Error![]u8 {
    return encodeParts(gpa, &.{.{ .name = "", .mesh = mesh }});
}

/// Encodes named nodes in a shared GLB buffer; nodes can reference the same mesh.
pub fn encodeParts(gpa: Allocator, parts: []const Part) common.Error![]u8 {
    if (parts.len == 0) return error.EmptyMesh;
    var scene: Scene = .{};
    defer scene.deinit(gpa);
    const ids = try gpa.alloc(usize, parts.len);
    defer gpa.free(ids);
    const nodes = try gpa.alloc(Node, parts.len);
    defer gpa.free(nodes);
    const objects = try gpa.alloc(Object, parts.len);
    defer gpa.free(objects);
    var built: usize = 0;
    defer for (objects[0..built]) |object| gpa.free(object.primitives);
    var mesh_ids: std.AutoHashMapUnmanaged(*const Mesh, usize) = .empty;
    defer mesh_ids.deinit(gpa);
    for (parts, ids, nodes, 0..) |part, *id, *node, i| {
        if (!std.unicode.utf8ValidateSlice(part.name)) return error.InvalidTopology;
        if (!part.translation.isFinite()) return error.NonFiniteGeometry;
        const entry = try mesh_ids.getOrPut(gpa, part.mesh);
        if (!entry.found_existing) {
            objects[built] = try scene.addMesh(gpa, part.mesh);
            entry.value_ptr.* = built;
            built += 1;
        }
        id.* = i;
        node.* = .{
            .mesh = entry.value_ptr.*,
            .name = if (part.name.len == 0) null else part.name,
            .translation = if (part.translation.eql(.zero)) null else yUp(part.translation).toArray(),
        };
    }
    const json = try std.json.Stringify.valueAlloc(gpa, .{
        .asset = .{ .version = "2.0" },
        .scene = 0,
        .scenes = .{.{ .nodes = ids }},
        .nodes = nodes,
        .meshes = objects[0..built],
        .buffers = .{.{ .byteLength = scene.bin_len }},
        .bufferViews = scene.views.items,
        .accessors = scene.accessors.items,
        .materials = if (scene.materials.items.len != 0) scene.materials.items else @as(?[]Material, null),
    }, .{ .emit_null_optional_fields = false });
    defer gpa.free(json);
    const padding = (4 - json.len % 4) % 4;
    const total = 28 + @as(u64, json.len) + padding + scene.bin_len;
    if (total > std.math.maxInt(u32)) return error.OutputTooLarge;
    var out = try Bytes.initCapacity(gpa, @intCast(total));
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "glTF");
    try appendInt(&out, gpa, u32, 2);
    try appendInt(&out, gpa, u32, @intCast(total));
    try appendInt(&out, gpa, u32, @intCast(json.len + padding));
    try out.appendSlice(gpa, "JSON");
    try out.appendSlice(gpa, json);
    try out.appendNTimes(gpa, ' ', padding);
    try appendInt(&out, gpa, u32, @intCast(scene.bin_len));
    try out.appendSlice(gpa, "BIN\x00");
    for (scene.groups.items) |group| try out.appendSlice(gpa, group.bytes.items);
    return out.toOwnedSlice(gpa);
}

fn yUp(v: Vec3) Vec3 {
    return .init(v.x, v.z, -v.y);
}

fn triplanar(p: Vec3, n: Vec3) Mesh.Uv {
    const x = @abs(n.x);
    const y = @abs(n.y);
    const z = @abs(n.z);
    if (z >= x and z >= y) return .{ @floatCast(p.x), @floatCast(p.y) };
    if (x >= y) return .{ @floatCast(p.y), @floatCast(p.z) };
    return .{ @floatCast(p.x), @floatCast(p.z) };
}

test "GLB nodes keep mesh, material, UV accessor and BIN offsets separate" {
    const gpa = std.testing.allocator;
    var a: Mesh = .empty;
    defer a.deinit(gpa);
    for ([_]Vec3{ .zero, .unit_x, .unit_y, .unit_z }) |p| _ = try a.addVert(gpa, p);
    _ = try a.addFace(gpa, &.{ 0, 1, 2 }, 0, null);
    _ = try a.addFace(gpa, &.{ 1, 0, 3 }, 0, null);
    try a.ensureUvs(gpa);
    a.corner_uvs.items[0] = .{ 0.125, 0.75 };
    a.faces.items[0].smooth = .{ .angle_deg = 100, .weighted = false };
    var mat = Mesh.Material.default;
    mat.name = "first";
    try a.assignMaterial(gpa, mat, null);
    var b = try a.clone(gpa);
    defer b.deinit(gpa);
    b.corner_uvs.clearRetainingCapacity();
    b.translate(.unit_x);
    mat.name = "second";
    try b.assignMaterial(gpa, mat, null);
    const bytes = try encodeParts(gpa, &.{
        .{ .name = "One", .mesh = &a },
        .{ .name = "Two", .mesh = &b },
        .{ .name = "Instance", .mesh = &a, .translation = .init(2, 3, 4) },
    });
    defer gpa.free(bytes);
    const json_len = std.mem.readInt(u32, bytes[12..16], .little);
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, bytes[20..][0..json_len], .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    const nodes = root.get("nodes").?.array.items;
    const meshes = root.get("meshes").?.array.items;
    try std.testing.expectEqualStrings("Two", nodes[1].object.get("name").?.string);
    const i = nodes[1].object.get("mesh").?.integer;
    const prim = meshes[@intCast(i)].object.get("primitives").?.array.items[0].object;
    try std.testing.expectEqual(@as(i64, 2), prim.get("material").?.integer);
    try std.testing.expectEqual(@as(usize, 2), meshes.len);
    try std.testing.expectEqual(nodes[0].object.get("mesh").?.integer, nodes[2].object.get("mesh").?.integer);
    const t = nodes[2].object.get("translation").?.array.items;
    for (t, [_]f64{ 2, 4, -3 }) |item, expected| {
        const actual = switch (item) {
            .float => item.float,
            .integer => @as(f64, @floatFromInt(item.integer)),
            else => return error.InvalidTopology,
        };
        try std.testing.expectEqual(expected, actual);
    }
    const attrs = meshes[0].object.get("primitives").?.array.items[0].object.get("attributes").?.object;
    const uvi = attrs.get("TEXCOORD_0").?.integer;
    try std.testing.expect(prim.get("attributes").?.object.get("TEXCOORD_0") != null);
    const accessors = root.get("accessors").?.array.items;
    try std.testing.expectEqualStrings("VEC2", accessors[@intCast(uvi)].object.get("type").?.string);
    const views = root.get("bufferViews").?.array.items;
    const bin = bytes[28 + json_len ..];
    try std.testing.expectEqual(@as(i64, 192), views[1].object.get("byteOffset").?.integer);
    try std.testing.expectEqual(@as(f32, 1), @as(f32, @bitCast(std.mem.readInt(u32, bin[192..196], .little))));
    try std.testing.expectEqual(@as(f32, 0.125), @as(f32, @bitCast(std.mem.readInt(u32, bin[24..28], .little))));
    try std.testing.expectEqual(@as(f32, 0.75), @as(f32, @bitCast(std.mem.readInt(u32, bin[28..32], .little))));
    try std.testing.expectEqual(@as(f32, 1), @as(f32, @bitCast(std.mem.readInt(u32, bin[216..220], .little))));
    try std.testing.expectApproxEqAbs(@as(f32, @sqrt(0.5)), @as(f32, @bitCast(std.mem.readInt(u32, bin[16..20], .little))), 1e-6);
}
