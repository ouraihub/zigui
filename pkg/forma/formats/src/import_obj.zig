const std = @import("std");
const common = @import("common.zig");
const Mesh = common.Mesh;
const Vec3 = common.Vec3;
const ImportError = common.ImportError;

pub fn decode(gpa: std.mem.Allocator, bytes: []const u8, yup: bool, op_id: u32) ImportError!Mesh {
    var mesh: Mesh = .empty;
    errdefer mesh.deinit(gpa);
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        var fields = std.mem.tokenizeAny(u8, line, " \t\r");
        const kind = fields.next() orelse continue;
        if (std.mem.eql(u8, kind, "v")) {
            if (mesh.verts.items.len == 800_000) return error.ImportLimit;
            const x = try number(fields.next() orelse return error.InvalidData);
            const y = try number(fields.next() orelse return error.InvalidData);
            const z = try number(fields.next() orelse return error.InvalidData);
            _ = try mesh.addVert(gpa, orient(.init(x, y, z), yup));
        } else if (std.mem.eql(u8, kind, "f")) {
            if (mesh.faces.items.len == 200_000) return error.ImportLimit;
            var indices: std.ArrayList(u32) = .empty;
            defer indices.deinit(gpa);
            while (fields.next()) |field| {
                if (field[0] == '#') break;
                if (indices.items.len == 1024) return error.ImportLimit;
                const slash = std.mem.indexOfScalar(u8, field, '/') orelse field.len;
                const text = field[0..slash];
                const parsed = std.fmt.parseInt(i64, text, 10) catch return error.InvalidData;
                if (parsed == 0) return error.InvalidIndex;
                const count: i64 = @intCast(mesh.verts.items.len);
                const index = if (parsed < 0) count + parsed else parsed - 1;
                if (index < 0 or index >= count) return error.InvalidIndex;
                try indices.append(gpa, @intCast(index));
            }
            if (indices.items.len < 3) return error.InvalidData;
            if (indices.items.len > 800_000 - mesh.corners.items.len) return error.ImportLimit;
            _ = try mesh.addFace(gpa, indices.items, op_id, null);
        }
    }
    if (mesh.verts.items.len == 0 or mesh.faces.items.len == 0) return error.EmptyMesh;
    return mesh;
}

fn number(text: []const u8) ImportError!f64 {
    const result = std.fmt.parseFloat(f64, text) catch return error.InvalidData;
    return if (std.math.isFinite(result)) result else error.InvalidData;
}

fn orient(v: Vec3, yup: bool) Vec3 {
    return if (yup) .init(v.x, -v.z, v.y) else v;
}
