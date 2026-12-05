const std = @import("std");
const common = @import("common.zig");
const Allocator = common.Allocator;
const Mesh = common.Mesh;
const Vec3 = common.Vec3;
const Bytes = common.Bytes;
const appendInt = common.appendInt;

const Group = struct {
    bytes: Bytes = .empty,
    bounds: common.forma_mesh.Aabb = .empty(),
};
const Primitive = struct {
    attributes: struct { POSITION: usize, NORMAL: usize },
    material: ?usize,
};
const View = struct {
    buffer: u32 = 0,
    byteOffset: usize,
    byteLength: usize,
    byteStride: u32 = 24,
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

pub fn encode(gpa: Allocator, mesh: *const Mesh) common.Error![]u8 {
    try common.validate(mesh);
    const has_materials = mesh.materials.items.len > 0;
    for (mesh.materials.items) |mat| {
        if (!std.unicode.utf8ValidateSlice(mat.name)) return error.InvalidMaterial;
        for (mat.color ++ [2]f32{ mat.metallic, mat.roughness }) |x|
            if (!(x >= 0 and x <= 1)) return error.InvalidMaterial;
    }
    const groups = try gpa.alloc(Group, @max(1, mesh.materials.items.len));
    @memset(groups, .{});
    defer {
        for (groups) |*group| group.bytes.deinit(gpa);
        gpa.free(groups);
    }
    var triangulator: common.Triangulator = .empty;
    defer triangulator.deinit(gpa);
    var bin_len: u64 = 0;
    for (mesh.faces.items, 0..) |face, fi| {
        const id = if (has_materials) face.mat_id else 0;
        if (id >= groups.len or (!has_materials and face.mat_id != 0))
            return error.InvalidMaterial;
        const group = &groups[id];
        for (try common.faceTriangles(&triangulator, gpa, mesh, fi)) |tri| {
            const p = try common.narrowTriangle(mesh.verts.items, tri);
            const n = yUp(try common.normal(p[0], p[1], p[2]));
            bin_len += 72;
            if (bin_len > std.math.maxInt(u32)) return error.OutputTooLarge;
            for (p) |v| {
                const pos = yUp(v);
                group.bounds.include(pos);
                try common.appendVec(&group.bytes, gpa, pos);
                try common.appendVec(&group.bytes, gpa, n);
            }
        }
    }
    var primitives: std.ArrayList(Primitive) = .empty;
    defer primitives.deinit(gpa);
    var views: std.ArrayList(View) = .empty;
    defer views.deinit(gpa);
    var accessors: std.ArrayList(Accessor) = .empty;
    defer accessors.deinit(gpa);
    var offset: usize = 0;
    for (groups, 0..) |group, id| {
        const size = group.bytes.items.len;
        if (size == 0) continue;
        const view = views.items.len;
        const accessor = accessors.items.len;
        try primitives.append(gpa, .{
            .attributes = .{ .POSITION = accessor, .NORMAL = accessor + 1 },
            .material = if (has_materials) id else null,
        });
        try views.append(gpa, .{ .byteOffset = offset, .byteLength = size });
        try accessors.appendSlice(gpa, &.{
            .{
                .bufferView = view,
                .count = size / 24,
                .min = group.bounds.min.toArray(),
                .max = group.bounds.max.toArray(),
            },
            .{ .bufferView = view, .byteOffset = 12, .count = size / 24 },
        });
        offset += size;
    }
    const materials = try gpa.alloc(Material, mesh.materials.items.len);
    defer gpa.free(materials);
    for (materials, mesh.materials.items) |*dest, mat| dest.* = .{
        .name = mat.name,
        .pbrMetallicRoughness = .{
            .baseColorFactor = mat.color,
            .metallicFactor = mat.metallic,
            .roughnessFactor = mat.roughness,
        },
        .alphaMode = if (mat.color[3] < 1) "BLEND" else null,
    };
    const json = try std.json.Stringify.valueAlloc(gpa, .{
        .asset = .{ .version = "2.0" },
        .scene = 0,
        .scenes = .{.{ .nodes = .{0} }},
        .nodes = .{.{ .mesh = 0 }},
        .meshes = .{.{ .primitives = primitives.items }},
        .buffers = .{.{ .byteLength = bin_len }},
        .bufferViews = views.items,
        .accessors = accessors.items,
        .materials = if (has_materials) materials else @as(?[]Material, null),
    }, .{ .emit_null_optional_fields = false });
    defer gpa.free(json);
    const padding = (4 - json.len % 4) % 4;
    const total = 28 + @as(u64, json.len) + padding + bin_len;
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
    try appendInt(&out, gpa, u32, @intCast(bin_len));
    try out.appendSlice(gpa, "BIN\x00");
    for (groups) |group| try out.appendSlice(gpa, group.bytes.items);
    return out.toOwnedSlice(gpa);
}

fn yUp(v: Vec3) Vec3 {
    return .init(v.x, v.z, -v.y);
}
