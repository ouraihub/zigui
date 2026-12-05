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
    var ids: [3]u32 = undefined;
    var n: usize = 0;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |raw| {
        var fields = std.mem.tokenizeAny(u8, std.mem.trim(u8, raw, " \t\r"), " \t\r");
        if (!std.mem.eql(u8, fields.next() orelse continue, "vertex")) continue;
        const x = std.fmt.parseFloat(f64, fields.next() orelse return error.InvalidData) catch return error.InvalidData;
        const y = std.fmt.parseFloat(f64, fields.next() orelse return error.InvalidData) catch return error.InvalidData;
        const z = std.fmt.parseFloat(f64, fields.next() orelse return error.InvalidData) catch return error.InvalidData;
        ids[n] = try mesh.addVert(gpa, orient(.init(x, y, z), yup));
        n += 1;
        if (n == 3) {
            _ = try mesh.addFace(gpa, &ids, op_id, null);
            n = 0;
        }
    }
    if (n != 0 or mesh.faces.items.len == 0) return error.InvalidData;
    return mesh;
}

fn orient(v: Vec3, yup: bool) Vec3 {
    return if (yup) .init(v.x, -v.z, v.y) else v;
}
