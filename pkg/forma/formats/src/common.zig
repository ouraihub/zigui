const std = @import("std");
pub const forma_mesh = @import("zigui_forma_mesh");
pub const Allocator = std.mem.Allocator;
pub const Mesh = forma_mesh.Mesh;
pub const Vec3 = forma_mesh.Vec3;
pub const Triangulator = forma_mesh.Triangulator;
pub const Tri = Triangulator.Tri;
pub const Bytes = std.ArrayList(u8);
pub const Error = Allocator.Error || error{
    EmptyMesh,
    NonFiniteGeometry,
    InvalidTopology,
    DegenerateGeometry,
    InvalidMaterial,
    Float32PrecisionLoss,
    InvalidThreeMfTopology,
    UnsupportedStepInput,
    OutputTooLarge,
};
pub const ImportError = Mesh.Error || error{
    InvalidData,
    InvalidIndex,
    UnsupportedFormat,
    EmptyMesh,
    InvalidBinary,
    ImportLimit,
};

pub fn validate(mesh: *const Mesh) Error!void {
    if (mesh.verts.items.len == 0 or mesh.faces.items.len == 0) return error.EmptyMesh;
    for (mesh.verts.items) |v| if (!v.isFinite()) return error.NonFiniteGeometry;
    for (mesh.faces.items) |f| {
        const start: usize = f.start;
        if (f.len < 3 or start > mesh.corners.items.len or
            f.len > mesh.corners.items.len - start) return error.InvalidTopology;
        for (mesh.corners.items[start..][0..f.len]) |v|
            if (v >= mesh.verts.items.len) return error.InvalidTopology;
    }
}

pub fn unit(v: Vec3) Error!Vec3 {
    const scale = @max(@abs(v.x), @abs(v.y), @abs(v.z));
    if (!v.isFinite() or scale == 0) return error.DegenerateGeometry;
    const scaled = v.div(scale);
    return scaled.div(scaled.len());
}

pub fn normal(a: Vec3, b: Vec3, c: Vec3) Error!Vec3 {
    return unit((try unit(b.sub(a))).cross(try unit(c.sub(a))));
}

pub fn polygonNormal(verts: []const Vec3, corners: []const u32) Error!Vec3 {
    const origin = verts[corners[0]];
    var scale: f64 = 0;
    for (corners[1..]) |i| {
        const d = verts[i].sub(origin);
        if (!d.isFinite()) return error.DegenerateGeometry;
        scale = @max(scale, @abs(d.x), @abs(d.y), @abs(d.z));
    }
    if (scale == 0) return error.DegenerateGeometry;
    var sum = Vec3.zero;
    var a = verts[corners[1]].sub(origin).div(scale);
    for (corners[2..]) |i| {
        const b = verts[i].sub(origin).div(scale);
        sum = sum.add(a.cross(b));
        a = b;
    }
    return unit(sum);
}

pub fn faceTriangles(
    t: *Triangulator,
    gpa: Allocator,
    mesh: *const Mesh,
    fi: usize,
) Error![]const Tri {
    const corners = mesh.faceCorners(fi);
    const verts = mesh.verts.items;
    const n = try polygonNormal(verts, corners);
    const tris = try t.run(gpa, mesh, fi);
    if (tris.len != corners.len - 2) return error.DegenerateGeometry;
    if (corners.len == 4 and !validTriangles(verts, tris, n)) {
        const a, const b, const c, const d = corners[0..4].*;
        t.tris.items[0] = if (tris[0][0] == a) .{ b, c, d } else .{ a, b, c };
        t.tris.items[1] = if (t.tris.items[0][0] == b) .{ b, d, a } else .{ a, c, d };
    }
    if (!validTriangles(verts, tris, n)) return error.DegenerateGeometry;
    return tris;
}

fn validTriangles(verts: []const Vec3, tris: []const Tri, n: Vec3) bool {
    for (tris) |t| {
        const tn = normal(verts[t[0]], verts[t[1]], verts[t[2]]) catch return false;
        if (tn.dot(n) <= 0) return false;
    }
    return true;
}

pub fn narrow(v: Vec3) Error!Vec3 {
    const x: f32 = @floatCast(v.x);
    const y: f32 = @floatCast(v.y);
    const z: f32 = @floatCast(v.z);
    const p = Vec3.init(x, y, z);
    if (!p.isFinite()) return error.Float32PrecisionLoss;
    return p;
}

pub fn narrowTriangle(verts: []const Vec3, tri: Tri) Error![3]Vec3 {
    const a = verts[tri[0]];
    const b = verts[tri[1]];
    const c = verts[tri[2]];
    const p = [3]Vec3{ try narrow(a), try narrow(b), try narrow(c) };
    const n = normal(p[0], p[1], p[2]) catch return error.Float32PrecisionLoss;
    if (n.dot(try normal(a, b, c)) <= 0) return error.Float32PrecisionLoss;
    return p;
}

pub fn appendInt(out: *Bytes, gpa: Allocator, comptime T: type, value: T) Allocator.Error!void {
    var raw: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &raw, value, .little);
    try out.appendSlice(gpa, &raw);
}

pub fn appendVec(out: *Bytes, gpa: Allocator, v: Vec3) Allocator.Error!void {
    for (v.toArray()) |x| {
        const component: f32 = @floatCast(x);
        try appendInt(out, gpa, u32, @bitCast(component));
    }
}
