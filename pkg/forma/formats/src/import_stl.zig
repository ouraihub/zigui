const std = @import("std");
const common = @import("common.zig");
const Mesh = common.Mesh;
const Vec3 = common.Vec3;
const ImportError = common.ImportError;

pub fn decode(gpa: std.mem.Allocator, bytes: []const u8, yup: bool, op_id: u32) ImportError!Mesh {
    if (bytes.len >= 84) {
        const count = std.mem.readInt(u32, bytes[80..84], .little);
        const required = @as(u64, 84) + @as(u64, count) * 50;
        if (required == bytes.len) return binary(gpa, bytes, count, yup, op_id);
    }
    return text(gpa, bytes, yup, op_id);
}

fn binary(gpa: std.mem.Allocator, bytes: []const u8, count: u32, yup: bool, op_id: u32) ImportError!Mesh {
    if (count > 200_000) return error.ImportLimit;
    var mesh: Mesh = .empty;
    errdefer mesh.deinit(gpa);
    try mesh.reserve(gpa, @as(usize, count) * 3, count, @as(usize, count) * 3);
    for (0..count) |i| {
        const base = 84 + i * 50;
        var ids: [3]u32 = undefined;
        for (0..3) |j| {
            const p = base + 12 + j * 12;
            const x: f32 = @bitCast(std.mem.readInt(u32, bytes[p..][0..4], .little));
            const y: f32 = @bitCast(std.mem.readInt(u32, bytes[p + 4 ..][0..4], .little));
            const z: f32 = @bitCast(std.mem.readInt(u32, bytes[p + 8 ..][0..4], .little));
            ids[j] = try mesh.addVert(gpa, orient(.init(x, y, z), yup));
        }
        _ = try mesh.addFace(gpa, &ids, op_id, null);
    }
    if (mesh.faces.items.len == 0) return error.EmptyMesh;
    return mesh;
}

fn text(gpa: std.mem.Allocator, bytes: []const u8, yup: bool, op_id: u32) ImportError!Mesh {
    var mesh: Mesh = .empty;
    errdefer mesh.deinit(gpa);
    var fields = std.mem.tokenizeAny(u8, bytes, " \t\r\n");
    if (!nextIs(&fields, "solid")) return error.InvalidData;
    // The optional solid name occupies the rest of the header line.
    if (std.mem.indexOfScalar(u8, fields.buffer[fields.index..], '\n')) |end| {
        fields.index += end + 1;
    } else return error.InvalidData;
    while (fields.next()) |token| {
        if (std.mem.eql(u8, token, "endsolid")) {
            if (mesh.faces.items.len == 0) return error.EmptyMesh;
            return mesh;
        }
        if (!std.mem.eql(u8, token, "facet") or !nextIs(&fields, "normal")) return error.InvalidData;
        _ = try point(&fields);
        if (!nextIs(&fields, "outer") or !nextIs(&fields, "loop")) return error.InvalidData;
        if (mesh.faces.items.len == 200_000) return error.ImportLimit;
        var ids: [3]u32 = undefined;
        for (&ids) |*id| {
            if (!nextIs(&fields, "vertex")) return error.InvalidData;
            id.* = try mesh.addVert(gpa, orient(try point(&fields), yup));
        }
        if (!nextIs(&fields, "endloop") or !nextIs(&fields, "endfacet")) return error.InvalidData;
        _ = try mesh.addFace(gpa, &ids, op_id, null);
    }
    return error.InvalidData;
}

const Tokens = std.mem.TokenIterator(u8, .any);

fn nextIs(fields: *Tokens, expected: []const u8) bool {
    return std.mem.eql(u8, fields.next() orelse return false, expected);
}

fn point(fields: *Tokens) ImportError!Vec3 {
    var xyz: [3]f64 = undefined;
    for (&xyz) |*v| {
        v.* = std.fmt.parseFloat(f64, fields.next() orelse return error.InvalidData) catch return error.InvalidData;
        if (!std.math.isFinite(v.*)) return error.InvalidData;
    }
    return .init(xyz[0], xyz[1], xyz[2]);
}

fn orient(v: Vec3, yup: bool) Vec3 {
    return if (yup) .init(v.x, -v.z, v.y) else v;
}
