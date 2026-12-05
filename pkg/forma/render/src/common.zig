const std = @import("std");
const forma_mesh = @import("zigui_forma_mesh");

const Allocator = std.mem.Allocator;
const Mesh = forma_mesh.Mesh;
const Vec3 = forma_mesh.Vec3;

pub const Error = error{
    InvalidSize,
    InvalidTitle,
    EmptyMesh,
    NonFiniteData,
    InvalidTopology,
} || Allocator.Error;

pub const Bounds = struct {
    min: Vec3,
    max: Vec3,

    pub fn center(self: Bounds) Vec3 {
        return self.min.scale(0.5).add(self.max.scale(0.5));
    }

    pub fn size(self: Bounds) Vec3 {
        return self.max.sub(self.min);
    }
};

pub const Edge = struct {
    a: u32,
    b: u32,
    first: usize,
    second: ?usize,
};

pub const Prepared = struct {
    bounds: Bounds,
    normals: []Vec3,
    edges: []Edge,

    pub fn deinit(self: *Prepared, gpa: Allocator) void {
        gpa.free(self.normals);
        gpa.free(self.edges);
        self.* = undefined;
    }
};

fn finiteMaterial(m: forma_mesh.Material) bool {
    for (m.color) |v| if (!std.math.isFinite(v)) return false;
    return std.math.isFinite(m.metallic) and std.math.isFinite(m.roughness);
}

pub fn prepare(gpa: Allocator, mesh: *const Mesh) Error!Prepared {
    if (mesh.verts.items.len == 0 or mesh.faces.items.len == 0) return error.EmptyMesh;

    var min = Vec3.splat(std.math.inf(f64));
    var max = Vec3.splat(-std.math.inf(f64));
    for (mesh.verts.items) |p| {
        if (!p.isFinite()) return error.NonFiniteData;
        min = min.min(p);
        max = max.max(p);
    }
    for (mesh.materials.items) |m| if (!finiteMaterial(m)) return error.NonFiniteData;

    var normals = try gpa.alloc(Vec3, mesh.faces.items.len);
    errdefer gpa.free(normals);
    var map = std.AutoHashMap(Key, usize).init(gpa);
    defer map.deinit();
    var edges: std.ArrayList(Edge) = .empty;
    errdefer edges.deinit(gpa);

    for (mesh.faces.items, 0..) |face, fi| {
        const start = @as(usize, face.start);
        const len = @as(usize, face.len);
        if (len < 3 or start > mesh.corners.items.len or len > mesh.corners.items.len - start)
            return error.InvalidTopology;
        const corners = mesh.corners.items[start .. start + len];
        for (corners) |vi| if (@as(usize, vi) >= mesh.verts.items.len) return error.InvalidTopology;
        var normal = Vec3.zero;
        for (corners, 0..) |vi, i| {
            const a = mesh.verts.items[vi];
            const b = mesh.verts.items[corners[(i + 1) % corners.len]];
            normal.x += (a.y - b.y) * (a.z + b.z);
            normal.y += (a.z - b.z) * (a.x + b.x);
            normal.z += (a.x - b.x) * (a.y + b.y);
        }
        if (!normal.isFinite()) return error.NonFiniteData;
        normals[fi] = normal.normalized();
        if (!normals[fi].isFinite()) return error.NonFiniteData;
        for (corners, 0..) |u, i| {
            const v = corners[(i + 1) % corners.len];
            if (u == v) continue;
            const key = if (u < v) Key{ .a = u, .b = v } else Key{ .a = v, .b = u };
            const found = try map.getOrPut(key);
            if (found.found_existing) {
                edges.items[found.value_ptr.*].second = fi;
            } else {
                found.value_ptr.* = edges.items.len;
                try edges.append(gpa, .{ .a = key.a, .b = key.b, .first = fi, .second = null });
            }
        }
    }
    const bounds_size = max.sub(min);
    if (!bounds_size.isFinite()) return error.NonFiniteData;

    return .{
        .bounds = .{ .min = min, .max = max },
        .normals = normals,
        .edges = try edges.toOwnedSlice(gpa),
    };
}

const Key = struct { a: u32, b: u32 };

pub fn color(mesh: *const Mesh, mat_id: u16) [3]f64 {
    if (mat_id < mesh.materials.items.len) {
        const c = mesh.materials.items[mat_id].color;
        return .{ c[0], c[1], c[2] };
    }
    const d = forma_mesh.Material.default.color;
    return .{ d[0], d[1], d[2] };
}

pub fn edgeSharp(edge: Edge, normals: []const Vec3) bool {
    const other = edge.second orelse return true;
    return normals[edge.first].dot(normals[other]) < @cos(22.0 * std.math.pi / 180.0);
}
