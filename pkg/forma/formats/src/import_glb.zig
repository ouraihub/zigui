const std = @import("std");
const common = @import("common.zig");
const Mesh = common.Mesh;
const Vec3 = common.Vec3;
const ImportError = common.ImportError;
const JsonValue = std.json.Value;

pub fn decode(gpa: std.mem.Allocator, bytes: []const u8, op_id: u32) ImportError!Mesh {
    if (bytes.len < 20 or !std.mem.eql(u8, bytes[0..4], "glTF") or std.mem.readInt(u32, bytes[4..8], .little) != 2)
        return error.InvalidData;
    const total = std.mem.readInt(u32, bytes[8..12], .little);
    if (total > bytes.len) return error.InvalidData;
    var pos: usize = 12;
    var json_bytes: []const u8 = &.{};
    var bin_bytes: []const u8 = &.{};
    while (pos + 8 <= total) {
        const len = std.mem.readInt(u32, bytes[pos..][0..4], .little);
        const kind = bytes[pos + 4 .. pos + 8];
        pos += 8;
        if (pos + len > total) return error.InvalidData;
        if (std.mem.eql(u8, kind, "JSON")) json_bytes = bytes[pos..][0..len] else if (std.mem.eql(u8, kind, "BIN\x00")) bin_bytes = bytes[pos..][0..len];
        pos += len;
    }
    if (json_bytes.len == 0) return error.InvalidData;
    var parsed = std.json.parseFromSlice(JsonValue, gpa, json_bytes, .{}) catch return error.InvalidData;
    defer parsed.deinit();
    var mesh: Mesh = .empty;
    errdefer mesh.deinit(gpa);
    const root = parsed.value;
    const meshes = array(root, "meshes") orelse return error.InvalidData;
    const nodes = array(root, "nodes");
    const scene_idx = number(root, "scene") orelse 0;
    const scenes = array(root, "scenes");
    if (scenes) |ss| {
        if (scene_idx >= ss.items.len) return error.InvalidData;
        const roots = array(ss.items[scene_idx], "nodes") orelse return error.InvalidData;
        for (roots.items) |n| try visitNode(gpa, &mesh, root, meshes, nodes, index(n) orelse return error.InvalidData, identity(), bin_bytes, op_id);
    } else {
        for (meshes.items, 0..) |_, i| try visitMesh(gpa, &mesh, root, meshes, i, identity(), bin_bytes, op_id);
    }
    if (mesh.faces.items.len == 0) return error.EmptyMesh;
    return mesh;
}

const Mat = [16]f64;
fn identity() Mat {
    return .{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 };
}

fn visitNode(gpa: std.mem.Allocator, mesh: *Mesh, root: JsonValue, meshes: []const JsonValue, nodes: ?[]const JsonValue, ni: usize, parent: Mat, bin: []const u8, op_id: u32) ImportError!void {
    const ns = nodes orelse return error.InvalidData;
    if (ni >= ns.len) return error.InvalidData;
    const node = ns[ni];
    const world = mul(parent, nodeTransform(node));
    if (number(node, "mesh")) |mi| try visitMesh(gpa, mesh, root, meshes, mi, world, bin, op_id);
    if (array(node, "children")) |children| for (children.items) |child| try visitNode(gpa, mesh, root, meshes, nodes, index(child) orelse return error.InvalidData, world, bin, op_id);
}

fn visitMesh(gpa: std.mem.Allocator, mesh: *Mesh, root: JsonValue, meshes: []const JsonValue, mi: usize, transform: Mat, bin: []const u8, op_id: u32) ImportError!void {
    if (mi >= meshes.len) return error.InvalidData;
    const primitives = array(meshes[mi], "primitives") orelse return error.InvalidData;
    const accessors = array(root, "accessors") orelse return error.InvalidData;
    const views = array(root, "bufferViews") orelse return error.InvalidData;
    for (primitives.items) |primitive| {
        const attrs = object(primitive, "attributes") orelse return error.InvalidData;
        const pos_idx = index(attrs.get("POSITION") orelse return error.InvalidData) orelse return error.InvalidData;
        const pos = accessors[pos_idx];
        const pv = views[indexValue(pos, "bufferView") orelse return error.InvalidData];
        const pcount = indexValue(pos, "count") orelse return error.InvalidData;
        const ptype = indexValue(pos, "componentType") orelse 5126;
        if (ptype != 5126 or !std.mem.eql(u8, string(pos, "type") orelse "", "VEC3")) return error.InvalidData;
        const pbase = indexValue(pv, "byteOffset") orelse 0;
        const pstride = indexValue(pv, "byteStride") orelse 12;
        const poff = indexValue(pos, "byteOffset") orelse 0;
        if (pbase + poff + (pcount -| 1) * pstride + 12 > bin.len) return error.InvalidData;
        const base: u32 = @intCast(mesh.verts.items.len);
        try mesh.reserve(gpa, pcount, pcount, pcount * 3);
        for (0..pcount) |i| {
            const o = pbase + poff + i * pstride;
            const v = Vec3.init(readF32(bin[o..]), readF32(bin[o + 4 ..]), readF32(bin[o + 8 ..]));
            _ = try mesh.addVert(gpa, apply(transform, .init(v.x, -v.z, v.y)));
        }
        const mode = indexValue(primitive, "mode") orelse 4;
        if (mode != 4) continue;
        if (primitive.object.get("indices")) |iv| {
            const ia = accessors[index(iv) orelse return error.InvalidData];
            const view = views[indexValue(ia, "bufferView") orelse return error.InvalidData];
            const count = indexValue(ia, "count") orelse return error.InvalidData;
            const comp = indexValue(ia, "componentType") orelse return error.InvalidData;
            const stride = indexValue(view, "byteStride") orelse switch (comp) {
                5121 => 1,
                5123 => 2,
                5125 => 4,
                else => return error.InvalidData,
            };
            const start = (indexValue(view, "byteOffset") orelse 0) + (indexValue(ia, "byteOffset") orelse 0);
            if (count % 3 != 0) return error.InvalidData;
            var k: usize = 0;
            while (k < count) : (k += 3) {
                var tri: [3]u32 = undefined;
                for (0..3) |j| {
                    const q = start + (k + j) * stride;
                    const n: u64 = switch (comp) {
                        5121 => if (q >= bin.len) return error.InvalidData else bin[q],
                        5123 => if (q + 2 > bin.len) return error.InvalidData else std.mem.readInt(u16, bin[q..][0..2], .little),
                        5125 => if (q + 4 > bin.len) return error.InvalidData else std.mem.readInt(u32, bin[q..][0..4], .little),
                        else => return error.InvalidData,
                    };
                    if (n >= pcount) return error.InvalidIndex;
                    tri[j] = base + @as(u32, @intCast(n));
                }
                _ = try mesh.addFace(gpa, &tri, op_id, null);
            }
        } else {
            var i: usize = 0;
            while (i + 2 < pcount) : (i += 3) _ = try mesh.addFace(gpa, &.{ base + @as(u32, @intCast(i)), base + @as(u32, @intCast(i + 1)), base + @as(u32, @intCast(i + 2)) }, op_id, null);
        }
    }
}

fn readF32(bytes: []const u8) f64 {
    return @as(f64, @floatCast(@as(f32, @bitCast(std.mem.readInt(u32, bytes[0..4], .little)))));
}
fn apply(m: Mat, v: Vec3) Vec3 {
    return .init(m[0] * v.x + m[4] * v.y + m[8] * v.z + m[12], m[1] * v.x + m[5] * v.y + m[9] * v.z + m[13], m[2] * v.x + m[6] * v.y + m[10] * v.z + m[14]);
}
fn mul(a: Mat, b: Mat) Mat {
    var c: Mat = undefined;
    for (0..4) |col| { for (0..4) |row| { c[col * 4 + row] = a[row] * b[col * 4] + a[4 + row] * b[col * 4 + 1] + a[8 + row] * b[col * 4 + 2] + a[12 + row] * b[col * 4 + 3]; } }
    return c;
}
fn nodeTransform(n: JsonValue) Mat {
    if (array(n, "matrix")) |a| if (a.items.len == 16) {
        var m: Mat = undefined;
        for (a.items, 0..) |v, i| m[i] = num(v);
        return m;
    };
    var m = identity();
    if (array(n, "translation")) |a| {
        if (a.items.len == 3) {
            m[12] = num(a.items[0]);
            m[13] = num(a.items[1]);
            m[14] = num(a.items[2]);
        }
    }
    return m;
}
fn object(v: JsonValue, key: []const u8) ?std.json.ObjectMap {
    return if (v == .object) if (v.object.get(key)) |x| if (x == .object) x.object else null else null else null;
}
fn array(v: JsonValue, key: []const u8) ?[]const JsonValue {
    return if (v == .object) if (v.object.get(key)) |x| if (x == .array) x.array.items else null else null else null;
}
fn index(v: JsonValue) ?usize {
    return if (v == .integer and v.integer >= 0) @intCast(v.integer) else null;
}
fn indexValue(v: JsonValue, key: []const u8) ?usize {
    return if (v == .object) if (v.object.get(key)) |x| index(x) else null else null;
}
fn number(v: JsonValue, key: []const u8) ?usize {
    return indexValue(v, key);
}
fn string(v: JsonValue, key: []const u8) ?[]const u8 {
    return if (v == .object) if (v.object.get(key)) |x| if (x == .string) x.string else null else null else null;
}
fn num(v: JsonValue) f64 {
    return if (v == .float) v.float else @floatFromInt(v.integer);
}
