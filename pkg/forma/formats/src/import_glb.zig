const std = @import("std");
const common = @import("common.zig");
const Mesh = common.Mesh;
const Vec3 = common.Vec3;
const ImportError = common.ImportError;
const Allocator = common.Allocator;
const Mat = [16]f64;

const Document = struct {
    buffers: []const struct { byteLength: usize, uri: ?[]const u8 = null },
    bufferViews: []const struct { buffer: usize, byteOffset: usize = 0, byteLength: usize, byteStride: ?usize = null },
    accessors: []const struct {
        bufferView: ?usize = null,
        byteOffset: usize = 0,
        componentType: u32,
        count: usize,
        type: []const u8,
        normalized: bool = false,
        sparse: ?std.json.Value = null,
    },
    meshes: []const struct { primitives: []const Primitive },
    nodes: []const Node = &.{},
    scenes: []const struct { nodes: []const usize = &.{} } = &.{},
    scene: ?usize = null,
    extensionsRequired: []const []const u8 = &.{},
};

const Primitive = struct {
    attributes: struct { POSITION: usize },
    indices: ?usize = null,
    mode: u32 = 4,
};

const Node = struct {
    mesh: ?usize = null,
    children: []const usize = &.{},
    matrix: ?Mat = null,
    translation: [3]f64 = .{ 0, 0, 0 },
    rotation: [4]f64 = .{ 0, 0, 0, 1 },
    scale: [3]f64 = .{ 1, 1, 1 },
    skin: ?usize = null,

    fn transform(self: Node) ImportError!Mat {
        if (self.matrix) |m| {
            if (m[3] != 0 or m[7] != 0 or m[11] != 0 or m[15] != 1) return error.InvalidData;
            for (m) |v| if (!std.math.isFinite(v)) return error.InvalidData;
            return m;
        }
        const x, const y, const z, const w = self.rotation;
        if (!std.math.isFinite(x * x + y * y + z * z + w * w) or @abs(x * x + y * y + z * z + w * w - 1) > 1e-4)
            return error.InvalidData;
        const sx, const sy, const sz = self.scale;
        const tx, const ty, const tz = self.translation;
        return .{
            sx * (1 - 2 * (y * y + z * z)), sx * 2 * (x * y + z * w),       sx * 2 * (x * z - y * w),       0,
            sy * 2 * (x * y - z * w),       sy * (1 - 2 * (x * x + z * z)), sy * 2 * (y * z + x * w),       0,
            sz * 2 * (x * z + y * w),       sz * 2 * (y * z - x * w),       sz * (1 - 2 * (x * x + y * y)), 0,
            tx,                             ty,                             tz,                             1,
        };
    }
};

const identity: Mat = .{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 };

pub fn decode(gpa: Allocator, bytes: []const u8, yup: bool, op_id: u32) ImportError!Mesh {
    if (bytes.len < 20 or !std.mem.eql(u8, bytes[0..4], "glTF") or
        uint(u32, bytes[4..]) != 2 or uint(u32, bytes[8..]) != bytes.len) return error.InvalidData;
    var chunks = bytes[12..];
    var json: ?[]const u8 = null;
    var bin: ?[]const u8 = null;
    while (chunks.len != 0) {
        if (chunks.len < 8) return error.InvalidData;
        const len = uint(u32, chunks);
        if (len % 4 != 0 or len > chunks.len - 8) return error.InvalidData;
        const kind = chunks[4..8];
        const data = chunks[8..][0..len];
        if (json == null) {
            if (!std.mem.eql(u8, kind, "JSON")) return error.InvalidData;
            json = data;
        } else if (std.mem.eql(u8, kind, "BIN\x00")) {
            if (bin != null) return error.InvalidData;
            bin = data;
        }
        chunks = chunks[8..][len..];
    }
    const parsed = std.json.parseFromSlice(Document, gpa, json orelse return error.InvalidData, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidData,
    };
    defer parsed.deinit();
    const doc = parsed.value;
    if (doc.extensionsRequired.len != 0 or doc.buffers.len != 1 or doc.buffers[0].uri != null)
        return error.UnsupportedFormat;
    const data = bin orelse return error.InvalidData;
    if (doc.buffers[0].byteLength > data.len) return error.InvalidData;
    var decoder: Decoder = .{ .gpa = gpa, .doc = doc, .bin = data[0..doc.buffers[0].byteLength], .yup = yup, .op_id = op_id };
    errdefer decoder.mesh.deinit(gpa);
    if (doc.scenes.len != 0) {
        const scene = doc.scene orelse 0;
        if (scene >= doc.scenes.len) return error.InvalidIndex;
        for (doc.scenes[scene].nodes) |i| try decoder.visit(i, identity, 0);
    } else if (doc.nodes.len != 0) {
        if (doc.nodes.len > 100_000) return error.ImportLimit;
        const child = try gpa.alloc(bool, doc.nodes.len);
        defer gpa.free(child);
        @memset(child, false);
        for (doc.nodes) |node| for (node.children) |i| {
            if (i >= child.len) return error.InvalidIndex;
            child[i] = true;
        };
        for (child, 0..) |is_child, i| if (!is_child) try decoder.visit(i, identity, 0);
    } else {
        for (doc.meshes, 0..) |_, i| try decoder.readMesh(i, identity);
    }
    if (decoder.mesh.faces.items.len == 0) return error.EmptyMesh;
    return decoder.mesh;
}

const Access = struct { data: []const u8, stride: usize, count: usize, width: usize };

const Decoder = struct {
    gpa: Allocator,
    doc: Document,
    bin: []const u8,
    yup: bool,
    op_id: u32,
    mesh: Mesh = .empty,
    visits: usize = 0,

    fn visit(self: *Decoder, i: usize, parent: Mat, depth: usize) ImportError!void {
        self.visits += 1;
        if (depth >= 64 or self.visits > 100_000) return error.ImportLimit;
        if (i >= self.doc.nodes.len) return error.InvalidIndex;
        const node = self.doc.nodes[i];
        if (node.skin != null) return error.UnsupportedFormat;
        const world = multiply(parent, try node.transform());
        if (node.mesh) |m| try self.readMesh(m, world);
        for (node.children) |c| try self.visit(c, world, depth + 1);
    }

    fn access(self: *Decoder, i: usize, positions: bool) ImportError!Access {
        if (i >= self.doc.accessors.len) return error.InvalidIndex;
        const a = self.doc.accessors[i];
        if (a.count == 0 or a.normalized or a.sparse != null) return error.UnsupportedFormat;
        const width: usize = if (positions) blk: {
            if (a.componentType != 5126 or !std.mem.eql(u8, a.type, "VEC3")) return error.UnsupportedFormat;
            break :blk 12;
        } else blk: {
            if (!std.mem.eql(u8, a.type, "SCALAR")) return error.InvalidData;
            break :blk switch (a.componentType) {
                5121 => 1,
                5123 => 2,
                5125 => 4,
                else => return error.UnsupportedFormat,
            };
        };
        const vi = a.bufferView orelse return error.UnsupportedFormat;
        if (vi >= self.doc.bufferViews.len) return error.InvalidIndex;
        const view = self.doc.bufferViews[vi];
        if (view.buffer != 0 or view.byteOffset > self.bin.len or view.byteLength > self.bin.len - view.byteOffset or a.byteOffset > view.byteLength)
            return error.InvalidData;
        const data = self.bin[view.byteOffset..][a.byteOffset..view.byteLength];
        const stride = view.byteStride orelse width;
        if (stride < width or data.len < width or a.count - 1 > (data.len - width) / stride) return error.InvalidData;
        return .{ .data = data, .stride = stride, .count = a.count, .width = width };
    }

    fn readMesh(self: *Decoder, i: usize, world: Mat) ImportError!void {
        if (i >= self.doc.meshes.len) return error.InvalidIndex;
        if (self.doc.meshes[i].primitives.len > 100_000) return error.ImportLimit;
        const axis_x = Vec3.init(world[0], world[1], world[2]);
        const axis_y = Vec3.init(world[4], world[5], world[6]);
        const axis_z = Vec3.init(world[8], world[9], world[10]);
        const det = axis_x.cross(axis_y).dot(axis_z);
        if (!std.math.isFinite(det) or det == 0) return error.InvalidData;
        for (self.doc.meshes[i].primitives) |p| {
            if (p.mode != 4) return error.UnsupportedFormat;
            const pos = try self.access(p.attributes.POSITION, true);
            const indices = if (p.indices) |k| try self.access(k, false) else null;
            const count = if (indices) |idx| idx.count else pos.count;
            if (count % 3 != 0) return error.InvalidData;
            if (pos.count > 800_000 - self.mesh.verts.items.len or count / 3 > 200_000 - self.mesh.faces.items.len)
                return error.ImportLimit;
            const base: u32 = @intCast(self.mesh.verts.items.len);
            try self.mesh.reserve(self.gpa, pos.count, count / 3, count);
            for (0..pos.count) |j| {
                const v = pos.data[j * pos.stride ..];
                const point = axis_x.scale(float(v)).add(axis_y.scale(float(v[4..]))).add(axis_z.scale(float(v[8..])))
                    .add(.init(world[12], world[13], world[14]));
                if (!point.isFinite()) return error.InvalidData;
                _ = try self.mesh.addVert(self.gpa, if (self.yup) .init(point.x, -point.z, point.y) else point);
            }
            for (0..count / 3) |j| {
                var face: [3]u32 = undefined;
                for (&face, 3 * j..3 * j + 3) |*id, k| {
                    const n = if (indices) |idx| blk: {
                        const d = idx.data[k * idx.stride ..];
                        break :blk switch (idx.width) {
                            1 => d[0],
                            2 => uint(u16, d),
                            4 => uint(u32, d),
                            else => unreachable,
                        };
                    } else k;
                    if (n >= pos.count) return error.InvalidIndex;
                    id.* = base + @as(u32, @intCast(n));
                }
                if (det < 0) std.mem.swap(u32, &face[1], &face[2]);
                _ = try self.mesh.addFace(self.gpa, &face, self.op_id, null);
            }
        }
    }
};

fn uint(comptime T: type, bytes: []const u8) T {
    return std.mem.readInt(T, bytes[0..@sizeOf(T)], .little);
}

fn float(bytes: []const u8) f64 {
    return @as(f32, @bitCast(uint(u32, bytes)));
}

fn multiply(a: Mat, b: Mat) Mat {
    var c: Mat = undefined;
    for (0..4) |col| {
        for (0..4) |row| c[col * 4 + row] = a[row] * b[col * 4] + a[4 + row] * b[col * 4 + 1] + a[8 + row] * b[col * 4 + 2] + a[12 + row] * b[col * 4 + 3];
    }
    return c;
}
