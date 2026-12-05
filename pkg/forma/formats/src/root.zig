//! In-memory 3D geometry encoders, independent of the scene and filesystem.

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
    return switch (format) {
        .glb => import_glb.decode(gpa, bytes, op_id),
        .obj => import_obj.decode(gpa, bytes, yup, op_id),
        .stl => import_stl.decode(gpa, bytes, yup, op_id),
    };
}

/// Available mesh encodings. GLB uses Y-up; the other formats preserve Z-up.
pub const Format = enum { glb, stl, obj, three_mf, step };
/// Encoding errors, including topology rejection for formats requiring a solid.
pub const Error = common.Error;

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
