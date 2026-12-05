const std = @import("std");
const common = @import("common.zig");
const shell = @import("shell.zig");
const Allocator = common.Allocator;
const Mesh = common.Mesh;
const Vec3 = common.Vec3;
const Bytes = common.Bytes;

const tolerance = 1e-9; // Meters; matches the advertised STEP uncertainty.
const header =
    \\ISO-10303-21;
    \\HEADER;
    \\FILE_DESCRIPTION(('Faceted planar solid'),'2;1');
    \\FILE_NAME('forma.step','1970-01-01T00:00:00',('Forma'),('Forma'),'Forma','Forma','');
    \\FILE_SCHEMA(('AUTOMOTIVE_DESIGN { 1 0 10303 214 1 1 1 1 }'));
    \\ENDSEC;
    \\DATA;
    \\#1=APPLICATION_CONTEXT('core data for automotive mechanical design processes');
    \\#2=APPLICATION_PROTOCOL_DEFINITION('international standard','automotive_design',2000,#1);
    \\#3=PRODUCT_CONTEXT('',#1,'mechanical');
    \\#4=PRODUCT('Forma','Forma','',(#3));
    \\#5=PRODUCT_DEFINITION_FORMATION('','',#4);
    \\#6=PRODUCT_DEFINITION_CONTEXT('part definition',#1,'design');
    \\#7=PRODUCT_DEFINITION('design','',#5,#6);
    \\#8=PRODUCT_DEFINITION_SHAPE('','',#7);
    \\#9=(LENGTH_UNIT()NAMED_UNIT(*)SI_UNIT($,.METRE.));
    \\#10=(NAMED_UNIT(*)PLANE_ANGLE_UNIT()SI_UNIT($,.RADIAN.));
    \\#11=(NAMED_UNIT(*)SI_UNIT($,.STERADIAN.)SOLID_ANGLE_UNIT());
    \\#12=UNCERTAINTY_MEASURE_WITH_UNIT(LENGTH_MEASURE(1.E-09),#9,'distance_accuracy_value','');
    \\#13=(GEOMETRIC_REPRESENTATION_CONTEXT(3)GLOBAL_UNCERTAINTY_ASSIGNED_CONTEXT((#12))
    \\ GLOBAL_UNIT_ASSIGNED_CONTEXT((#9,#10,#11))REPRESENTATION_CONTEXT('','3D'));
    \\#14=CARTESIAN_POINT('',(0.0,0.0,0.0));
    \\#15=AXIS2_PLACEMENT_3D('',#14,$,$);
    \\
;

const Edge = struct { id: u64, forward: bool, paired: bool = false };

pub fn encode(gpa: Allocator, mesh: *const Mesh) common.Error![]u8 {
    try common.validate(mesh);
    const verts = mesh.verts.items;
    const face_normals = try gpa.alloc(Vec3, mesh.faces.items.len);
    defer gpa.free(face_normals);
    try validate(gpa, mesh, face_normals);

    var out: Bytes = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, header);
    for (verts, 0..) |v, i| {
        const point = pointId(@intCast(i));
        try out.print(gpa, "#{d}=CARTESIAN_POINT('',({f}));\n", .{ point, coords(v) });
        try out.print(gpa, "#{d}=VERTEX_POINT('',#{d});\n", .{ point + 1, point });
    }
    var next = pointId(@intCast(verts.len));
    var edges: std.AutoHashMap(u64, Edge) = .init(gpa);
    defer edges.deinit();
    const faces = try gpa.alloc(u64, face_normals.len);
    defer gpa.free(faces);
    for (face_normals, faces, 0..) |normal, *face, fi| {
        const corners = mesh.faceCorners(fi);
        const oriented_start = next;
        next += corners.len;
        for (corners, 0..) |u, i| {
            const v = corners[(i + 1) % corners.len];
            const lo, const hi = .{ @min(u, v), @max(u, v) };
            const key = (@as(u64, lo) << 32) | hi;
            const entry = try edges.getOrPut(key);
            if (!entry.found_existing) {
                const d = try common.unit(verts[hi].sub(verts[lo]));
                try out.print(gpa, "#{d}=DIRECTION('',({f}));\n#{d}=VECTOR('',#{d},1.0);\n", .{
                    next, coords(d), next + 1, next,
                });
                try out.print(gpa, "#{d}=LINE('',#{d},#{d});\n", .{
                    next + 2, pointId(lo), next + 1,
                });
                try out.print(gpa, "#{d}=EDGE_CURVE('',#{d},#{d},#{d},.T.);\n", .{
                    next + 3, pointId(lo) + 1, pointId(hi) + 1, next + 2,
                });
                entry.value_ptr.* = .{ .id = next + 3, .forward = u == lo };
                next += 4;
            } else {
                const edge = entry.value_ptr;
                if (edge.paired or edge.forward == (u == lo)) return error.UnsupportedStepInput;
                edge.paired = true;
            }
            try out.print(gpa, "#{d}=ORIENTED_EDGE('',*,*,#{d},{s});\n", .{
                oriented_start + i, entry.value_ptr.id, if (u == lo) ".T." else ".F.",
            });
        }
        try out.print(gpa, "#{d}=EDGE_LOOP('',(", .{next});
        for (0..corners.len) |i| try ref(&out, gpa, i, oriented_start + i);
        try out.print(gpa, "));\n#{d}=FACE_OUTER_BOUND('',#{d},.T.);\n", .{ next + 1, next });
        const tangent = try common.unit(verts[corners[1]].sub(verts[corners[0]]));
        try out.print(gpa, "#{d}=DIRECTION('',({f}));\n#{d}=DIRECTION('',({f}));\n", .{
            next + 2, coords(normal), next + 3, coords(tangent),
        });
        try out.print(gpa, "#{d}=AXIS2_PLACEMENT_3D('',#{d},#{d},#{d});\n", .{
            next + 4, pointId(corners[0]), next + 2, next + 3,
        });
        try out.print(gpa, "#{d}=PLANE('',#{d});\n#{d}=ADVANCED_FACE('',(#{d}),#{d},.T.);\n", .{
            next + 5, next + 4, next + 6, next + 1, next + 5,
        });
        face.* = next + 6;
        next += 7;
    }
    var edge_iter = edges.valueIterator();
    while (edge_iter.next()) |edge| if (!edge.paired) return error.UnsupportedStepInput;
    try out.print(gpa, "#{d}=CLOSED_SHELL('',(", .{next});
    for (faces, 0..) |face, i| try ref(&out, gpa, i, face);
    try out.print(gpa, "));\n#{d}=MANIFOLD_SOLID_BREP('Forma',#{d});\n", .{ next + 1, next });
    try out.print(gpa, "#{d}=ADVANCED_BREP_SHAPE_REPRESENTATION('Forma',(#{d},#15),#13);\n", .{
        next + 2, next + 1,
    });
    try out.print(gpa, "#{d}=SHAPE_DEFINITION_REPRESENTATION(#8,#{d});\n", .{ next + 3, next + 2 });
    try out.appendSlice(gpa, "ENDSEC;\nEND-ISO-10303-21;\n");
    return out.toOwnedSlice(gpa);
}

fn validate(gpa: Allocator, mesh: *const Mesh, normals: []Vec3) common.Error!void {
    if (mesh.verts.items.len > std.math.maxInt(u32)) return error.OutputTooLarge;
    const verts = mesh.verts.items;
    const seen = try gpa.alloc(usize, verts.len);
    defer gpa.free(seen);
    @memset(seen, std.math.maxInt(usize));
    var tris: std.ArrayList(common.Tri) = .empty;
    defer tris.deinit(gpa);
    var triangulator: common.Triangulator = .empty;
    defer triangulator.deinit(gpa);
    for (normals, 0..) |*normal, fi| {
        const corners = mesh.faceCorners(fi);
        normal.* = try common.polygonNormal(verts, corners);
        const origin = verts[corners[0]];
        for (corners, 0..) |u, i| {
            const v = corners[(i + 1) % corners.len];
            const d = verts[v].sub(verts[u]);
            if (seen[u] == fi or !d.isFinite() or d.lenSq() <= tolerance * tolerance or
                !(@abs(verts[u].sub(origin).dot(normal.*)) <= tolerance))
                return error.UnsupportedStepInput;
            seen[u] = fi;
        }
        try tris.appendSlice(gpa, try common.faceTriangles(&triangulator, gpa, mesh, fi));
    }
    try shell.validate(gpa, verts, tris.items, error.UnsupportedStepInput, true);
    const overlaps = common.forma_mesh.intersections.intersects(gpa, verts, tris.items, null) catch |err|
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.InvalidGeometry => error.UnsupportedStepInput,
        };
    if (overlaps) return error.UnsupportedStepInput;
}

fn pointId(index: u32) u64 {
    return 16 + @as(u64, index) * 2;
}

fn ref(out: *Bytes, gpa: Allocator, i: usize, id: u64) Allocator.Error!void {
    if (i > 0) try out.append(gpa, ',');
    try out.print(gpa, "#{d}", .{id});
}

fn coords(v: Vec3) Coordinates {
    return .{ .v = v };
}

const Coordinates = struct {
    v: Vec3,

    pub fn format(self: Coordinates, w: *std.Io.Writer) std.Io.Writer.Error!void {
        for (self.v.toArray(), 0..) |x, i| {
            if (i > 0) try w.writeByte(',');
            var buffer: [64]u8 = undefined;
            const number = std.fmt.bufPrint(&buffer, "{e:.16}", .{x}) catch unreachable;
            const exponent = std.mem.indexOfScalar(u8, number, 'e').?;
            try w.writeAll(number[0..exponent]);
            try w.writeByte('E');
            try w.writeAll(number[exponent + 1 ..]);
        }
    }
};
