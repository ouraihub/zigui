//! In-memory 3D geometry encoders and decoders, independent of the scene and filesystem.

const std = @import("std");
const forma_mesh = @import("zigui_forma_mesh");
const common = @import("common.zig");
const glb = @import("glb.zig");
const obj = @import("obj.zig");
const stl = @import("stl.zig");
const three_mf = @import("three_mf.zig");
const step = @import("step.zig");
const import_glb = @import("import_glb.zig");
const import_obj = @import("import_obj.zig");
const import_stl = @import("import_stl.zig");

/// Supported in-memory mesh input formats.
pub const ImportFormat = enum { glb, obj, stl };
pub const ImportOptions = struct { yup: ?bool = null };
pub const ImportError = common.ImportError;

pub fn fromPath(path: []const u8) ImportError!ImportFormat {
    const dot = std.mem.lastIndexOfScalar(u8, path, '.') orelse return error.UnsupportedFormat;
    const ext = path[dot + 1 ..];
    if (std.ascii.eqlIgnoreCase(ext, "glb")) return .glb;
    if (std.ascii.eqlIgnoreCase(ext, "obj")) return .obj;
    if (std.ascii.eqlIgnoreCase(ext, "stl")) return .stl;
    return error.UnsupportedFormat;
}

pub fn decode(
    gpa: std.mem.Allocator,
    bytes: []const u8,
    format: ImportFormat,
    options: ImportOptions,
    op_id: u32,
) ImportError!forma_mesh.Mesh {
    const yup = options.yup orelse (format == .glb);
    var mesh = try switch (format) {
        .glb => import_glb.decode(gpa, bytes, yup, op_id),
        .obj => import_obj.decode(gpa, bytes, yup, op_id),
        .stl => import_stl.decode(gpa, bytes, yup, op_id),
    };
    errdefer mesh.deinit(gpa);
    try weldImported(gpa, &mesh);
    return mesh;
}

// STL and unindexed GLB carry a separate vertex for every triangle corner.
// Weld exact positions without rounding away small but intentional features.
fn weldImported(gpa: std.mem.Allocator, mesh: *forma_mesh.Mesh) ImportError!void {
    const vertices = mesh.verts.items;
    const remap = try gpa.alloc(u32, vertices.len);
    defer gpa.free(remap);
    const unused = std.math.maxInt(u32);
    @memset(remap, unused);
    for (mesh.corners.items) |id| remap[id] = 0;
    var ids: std.AutoHashMapUnmanaged([3]u64, u32) = .empty;
    defer ids.deinit(gpa);
    var count: u32 = 0;
    for (vertices, remap) |p, *id| {
        if (id.* == unused) continue;
        if (!p.isFinite()) return error.InvalidData;
        var key: [3]u64 = undefined;
        for (&key, p.toArray()) |*k, v| k.* = if (v == 0) 0 else @bitCast(v);
        const entry = try ids.getOrPut(gpa, key);
        if (!entry.found_existing) {
            entry.value_ptr.* = count;
            vertices[count] = p;
            count += 1;
        }
        id.* = entry.value_ptr.*;
    }
    mesh.verts.shrinkRetainingCapacity(count);
    for (mesh.corners.items) |*id| id.* = remap[id.*];
    for (mesh.faces.items, 0..) |_, fi| {
        const face = mesh.faceCorners(fi);
        for (face, 0..) |id, j| if (id == face[(j + 1) % face.len]) return error.InvalidData;
        _ = common.polygonNormal(mesh.verts.items, face) catch return error.InvalidData;
    }
}

/// Available mesh encodings. GLB uses Y-up; the other formats preserve Z-up.
pub const Format = enum { glb, stl, obj, three_mf, step };
/// Encoding errors, including topology rejection for formats requiring a solid.
pub const Error = common.Error;
pub const GlbPart = glb.Part;
pub const encodeGlbParts = glb.encodeParts;

/// Encodes a mesh in memory. The caller owns the result and frees it with `gpa`.
pub fn encode(
    gpa: std.mem.Allocator,
    mesh: *const forma_mesh.Mesh,
    format: Format,
) Error![]u8 {
    return switch (format) {
        .glb => glb.encode(gpa, mesh),
        .stl => stl.encode(gpa, mesh),
        .obj => obj.encode(gpa, mesh),
        .three_mf => three_mf.encode(gpa, mesh),
        .step => step.encode(gpa, mesh),
    };
}

test "export rejects nonfinite vertices and distinguishes open surfaces" {
    const gpa = std.testing.allocator;
    var mesh: forma_mesh.Mesh = .empty;
    defer mesh.deinit(gpa);
    for ([_]forma_mesh.Vec3{ .zero, .unit_x, .unit_y }) |p| {
        _ = try mesh.addVert(gpa, p);
    }
    _ = try mesh.addFace(gpa, &.{ 0, 1, 2 }, 0, null);
    try std.testing.expectError(error.InvalidThreeMfTopology, encode(gpa, &mesh, .three_mf));
    try std.testing.expectError(error.UnsupportedStepInput, encode(gpa, &mesh, .step));
    mesh.verts.items[0].z = std.math.nan(f64);
    inline for (@typeInfo(Format).@"enum".field_names, 0..) |_, value| {
        const format: Format = @fromBackingInt(@intCast(value));
        try std.testing.expectError(error.NonFiniteGeometry, encode(gpa, &mesh, format));
        try std.testing.expectError(error.EmptyMesh, encode(gpa, &forma_mesh.Mesh.empty, format));
    }
}

test "float32 formats reject triangles collapsed by serialization" {
    const gpa = std.testing.allocator;
    var mesh: forma_mesh.Mesh = .empty;
    defer mesh.deinit(gpa);
    for ([_]forma_mesh.Vec3{ .init(1e8, 0, 0), .init(1e8 + 1, 0, 0), .init(1e8, 1, 0) }) |p| {
        _ = try mesh.addVert(gpa, p);
    }
    _ = try mesh.addFace(gpa, &.{ 0, 1, 2 }, 0, null);
    try std.testing.expectError(error.Float32PrecisionLoss, encode(gpa, &mesh, .stl));
    try std.testing.expectError(error.Float32PrecisionLoss, encode(gpa, &mesh, .glb));
}

test "solid round trip welds STL and GLB and preserves axis conventions" {
    const gpa = std.testing.allocator;
    const source = "v 0 0 0\nv 1 0 0\nv 0 2 0\nv 0 0 3\nf 1 3 2\nf 1 2 4\nf 1 4 3\nf -3 -2 -1 # fourth face\n";
    var mesh = try decode(gpa, source, .obj, .{}, 1);
    defer mesh.deinit(gpa);
    for ([_]ImportFormat{ .obj, .stl, .glb }, [_]Format{ .obj, .stl, .glb }) |input, output| {
        const bytes = try encode(gpa, &mesh, output);
        defer gpa.free(bytes);
        var back = try decode(gpa, bytes, input, .{}, 2);
        defer back.deinit(gpa);
        var inv = try forma_mesh.Invariants.compute(gpa, &back);
        defer inv.deinit(gpa);
        try std.testing.expect(inv.isValidSolid());
        try std.testing.expectEqual(@as(usize, 4), inv.verts);
        try std.testing.expectEqual([3]f64{ 1, 2, 3 }, inv.size);
    }
}

test "ASCII STL requires complete facets" {
    const gpa = std.testing.allocator;
    const facet = "solid demo\nfacet normal 0 0 1\nouter loop\nvertex 0 0 0\nvertex 1 0 0\nvertex 0 2 0\nendloop\nendfacet\nendsolid demo\n";
    var mesh = try decode(gpa, facet, .stl, .{ .yup = true }, 0);
    defer mesh.deinit(gpa);
    try std.testing.expectEqual([3]f64{ 1, 0, 2 }, mesh.aabb().size().toArray());
    try std.testing.expectError(error.InvalidData, decode(gpa, "solid demo\nvertex 0 0 0\nendsolid demo", .stl, .{}, 0));
}
