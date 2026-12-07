//! Indexed convex-polyhedron clipping for metric offsets. Work in coordinates local to the mesh.
const std = @import("std");
const fm = @import("zigui_forma_mesh");
const Allocator = std.mem.Allocator;
const Mesh = fm.Mesh;
const Vec3 = fm.Vec3;

pub const Error = Mesh.Error || error{ InvalidSolid, UnsupportedGeometry, ImpossibleOffset };

pub const Plane = struct {
    normal: Vec3,
    distance: f64,

    pub fn at(self: Plane, p: Vec3) f64 {
        return self.normal.dot(p) - self.distance;
    }
};

pub const Shape = struct {
    origin: Vec3,
    eps: f64,
    volume: f64,
    planes: []Plane,

    pub fn init(gpa: Allocator, mesh: *const Mesh) Error!Shape {
        var inv = try fm.Invariants.compute(gpa, mesh);
        defer inv.deinit(gpa);
        if (!inv.isValidSolid() or inv.degenerate_faces != 0) return error.InvalidSolid;
        if (inv.components != 1) return error.UnsupportedGeometry;
        const bb = mesh.aabb();
        const origin = bb.center();
        const eps = @max(bb.size().len() * 2e-10, 1e-12);
        const planes = try gpa.alloc(Plane, mesh.faces.items.len);
        errdefer gpa.free(planes);
        for (planes, 0..) |*plane, fi| {
            const corners = mesh.faceCorners(fi);
            const p = mesh.verts.items[corners[0]];
            var area = Vec3.zero;
            for (1..corners.len - 1) |j| {
                const a = mesh.verts.items[corners[j]].sub(p);
                const b = mesh.verts.items[corners[j + 1]].sub(p);
                area = area.add(a.cross(b));
            }
            const normal = area.normalized();
            plane.* = .{ .normal = normal, .distance = normal.dot(p.sub(origin)) };
            for (corners, 0..) |v, j| {
                const a = mesh.verts.items[v];
                const b = mesh.verts.items[corners[(j + 1) % corners.len]];
                const c = mesh.verts.items[corners[(j + 2) % corners.len]];
                const d = b.sub(a);
                if (d.len() <= eps) return error.InvalidSolid;
                if (@abs(plane.at(a.sub(origin))) > eps or
                    normal.dot(d.normalized().cross(c.sub(b))) < -eps)
                    return error.UnsupportedGeometry;
            }
            for (mesh.verts.items) |v| {
                if (plane.at(v.sub(origin)) > eps) return error.UnsupportedGeometry;
            }
        }
        return .{ .origin = origin, .eps = eps, .volume = inv.volume, .planes = planes };
    }
};

const Face = struct {
    corners: std.ArrayList(u32) = .empty,
    source: ?usize = null,
};

pub fn edgeKey(a: u32, b: u32) u64 {
    return (@as(u64, @min(a, b)) << 32) | @max(a, b);
}

pub const Hull = struct {
    points: std.ArrayList(Vec3) = .empty,
    faces: std.ArrayList(Face) = .empty,
    scratch: std.ArrayList(u32) = .empty,
    intersections: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    rim: std.AutoHashMapUnmanaged(u64, [2]u32) = .empty,
    next: std.AutoHashMapUnmanaged(u32, u32) = .empty,

    pub fn init(gpa: Allocator, mesh: *const Mesh, origin: Vec3) Error!Hull {
        var out: Hull = .{};
        errdefer out.deinit(gpa);
        try out.points.ensureTotalCapacity(gpa, mesh.verts.items.len);
        for (mesh.verts.items) |p| out.points.appendAssumeCapacity(p.sub(origin));
        for (mesh.faces.items, 0..) |_, fi| {
            try out.faces.ensureUnusedCapacity(gpa, 1);
            var face: Face = .{ .source = fi };
            try face.corners.appendSlice(gpa, mesh.faceCorners(fi));
            out.faces.appendAssumeCapacity(face);
        }
        return out;
    }

    pub fn deinit(self: *Hull, gpa: Allocator) void {
        for (self.faces.items) |*f| f.corners.deinit(gpa);
        self.faces.deinit(gpa);
        self.points.deinit(gpa);
        self.scratch.deinit(gpa);
        self.intersections.deinit(gpa);
        self.rim.deinit(gpa);
        self.next.deinit(gpa);
    }

    fn side(self: *const Hull, plane: Plane, i: u32, eps: f64) f64 {
        const d = plane.at(self.points.items[i]);
        return if (@abs(d) <= eps) 0 else d;
    }

    fn intersection(self: *Hull, gpa: Allocator, a: u32, b: u32, da: f64, db: f64) Error!u32 {
        const key = edgeKey(a, b);
        if (self.intersections.get(key)) |i| return i;
        if (self.points.items.len >= std.math.maxInt(u32)) return error.MeshTooLarge;
        const i: u32 = @intCast(self.points.items.len);
        const p = self.points.items[a].lerp(self.points.items[b], da / (da - db));
        try self.points.append(gpa, p);
        try self.intersections.put(gpa, key, i);
        return i;
    }

    /// Keep the negative half-space. Neighboring faces share intersections by edge index.
    pub fn clip(self: *Hull, gpa: Allocator, plane: Plane, eps: f64) Error!bool {
        var outside = false;
        var inside = false;
        for (self.faces.items) |f| {
            for (f.corners.items) |v| {
                const d = self.side(plane, v, eps);
                outside = outside or d > 0;
                inside = inside or d < 0;
            }
            if (inside and outside) break;
        }
        if (!inside) return error.ImpossibleOffset;
        if (!outside) return false;

        self.intersections.clearRetainingCapacity();
        self.rim.clearRetainingCapacity();
        self.next.clearRetainingCapacity();
        var fi: usize = 0;
        while (fi < self.faces.items.len) {
            const f = &self.faces.items[fi];
            self.scratch.clearRetainingCapacity();
            const corners = f.corners.items;
            var a = corners[corners.len - 1];
            var da = self.side(plane, a, eps);
            var face_inside = da < 0;
            for (corners) |b| {
                const db = self.side(plane, b, eps);
                face_inside = face_inside or db < 0;
                if ((da < 0 and db > 0) or (da > 0 and db < 0)) {
                    const i = try self.intersection(gpa, a, b, da, db);
                    try self.scratch.append(gpa, i);
                }
                if (db <= 0) try self.scratch.append(gpa, b);
                a = b;
                da = db;
            }
            if (!face_inside or self.scratch.items.len < 3) {
                f.corners.deinit(gpa);
                // Keep order so repeated builds produce the same face order.
                _ = self.faces.orderedRemove(fi);
                continue;
            }
            const ring = self.scratch.items;
            for (ring, 0..) |u, j| {
                const v = ring[(j + 1) % ring.len];
                if (self.side(plane, u, eps) == 0 and self.side(plane, v, eps) == 0) {
                    const key = edgeKey(u, v);
                    if (!self.rim.remove(key)) try self.rim.put(gpa, key, .{ v, u });
                }
            }
            std.mem.swap(std.ArrayList(u32), &f.corners, &self.scratch);
            fi += 1;
        }

        if (self.rim.count() < 3) return error.ImpossibleOffset;
        var first: u32 = std.math.maxInt(u32);
        var it = self.rim.valueIterator();
        while (it.next()) |edge| {
            first = @min(first, edge[0]);
            const link = try self.next.getOrPut(gpa, edge[0]);
            if (link.found_existing) return error.ImpossibleOffset;
            link.value_ptr.* = edge[1];
        }
        try self.faces.ensureUnusedCapacity(gpa, 1);
        var cap: Face = .{};
        errdefer cap.corners.deinit(gpa);
        try cap.corners.ensureTotalCapacity(gpa, self.rim.count());
        var from: u32 = first;
        while (true) {
            cap.corners.appendAssumeCapacity(from);
            from = self.next.get(from) orelse return error.ImpossibleOffset;
            if (from == first) break;
            if (cap.corners.items.len == self.rim.count()) return error.ImpossibleOffset;
        }
        if (cap.corners.items.len != self.rim.count()) return error.ImpossibleOffset;
        self.faces.appendAssumeCapacity(cap);
        return true;
    }

    /// Reject bevels whose trims consume an entire original geometric face.
    pub fn requireSourcePlanes(self: *const Hull, gpa: Allocator, shape: Shape) Error!void {
        const present = try gpa.alloc(bool, shape.planes.len);
        defer gpa.free(present);
        @memset(present, false);
        for (self.faces.items) |f| if (f.source) |src| {
            present[src] = true;
        };
        // Coplanar input polygons may disappear individually after trimming.
        for (shape.planes, present) |plane, kept| {
            if (kept) continue;
            for (shape.planes, present) |candidate, candidate_kept| {
                if (candidate_kept and plane.normal.dot(candidate.normal) > 1 - 1e-12 and
                    @abs(plane.distance - candidate.distance) <= shape.eps) break;
            } else return error.ImpossibleOffset;
        }
    }

    pub fn emit(
        self: *Hull,
        gpa: Allocator,
        mesh: *const Mesh,
        origin: Vec3,
        tag_name: []const u8,
        preserve_sources: bool,
        op_id: u32,
    ) Error!Mesh {
        var out: Mesh = .empty;
        errdefer out.deinit(gpa);
        if (preserve_sources) {
            for (0..mesh.tagCount()) |i| _ = try out.internTag(gpa, mesh.tagName(@intCast(i)));
            for (mesh.materials.items) |mat| _ = try out.addMaterial(gpa, mat);
            out.next_lineage = mesh.next_lineage;
        }
        const tag = try out.internTag(gpa, tag_name);
        const indices = try gpa.alloc(u32, self.points.items.len);
        defer gpa.free(indices);
        const missing = std.math.maxInt(u32);
        @memset(indices, missing);
        for (self.faces.items) |f| {
            self.scratch.clearRetainingCapacity();
            for (f.corners.items) |i| {
                if (indices[i] == missing) {
                    indices[i] = try out.addVert(gpa, self.points.items[i].add(origin));
                }
                try self.scratch.append(gpa, indices[i]);
            }
            const source = if (preserve_sources) f.source else null;
            const fi = try out.addFace(
                gpa,
                self.scratch.items,
                op_id,
                if (source == null) tag else null,
            );
            if (source) |src| {
                const old = mesh.faces.items[src];
                out.faces.items[fi].tag_ids = old.tag_ids;
                out.faces.items[fi].tag_count = old.tag_count;
                out.faces.items[fi].mat_id = old.mat_id;
                out.faces.items[fi].lineage = old.lineage;
            }
        }
        return out;
    }
};

pub fn checkResult(
    gpa: Allocator,
    mesh: *const Mesh,
    max_volume: f64,
    components: usize,
) Error!void {
    var inv = try fm.Invariants.compute(gpa, mesh);
    defer inv.deinit(gpa);
    if (!inv.isValidSolid() or inv.degenerate_faces != 0 or inv.components != components or
        inv.signed_volume >= max_volume) return error.ImpossibleOffset;
}
