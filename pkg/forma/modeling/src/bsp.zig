const std = @import("std");
const mesh_mod = @import("zigui_forma_mesh");

const Allocator = std.mem.Allocator;
const Mesh = mesh_mod.Mesh;
const Vec3 = mesh_mod.Vec3;
const Material = mesh_mod.Material;

pub const Error = Allocator.Error;

const Vertex = struct { p: Vec3 };

pub const Meta = struct {
    tags: [Mesh.max_tags][]const u8 = undefined,
    tag_count: u8 = 0,
    material: ?Material = null,
};

pub const Polygon = struct {
    verts: std.ArrayList(Vertex) = .empty,
    normal: Vec3 = Vec3.zero,
    meta: Meta = .{},

    fn deinit(self: *Polygon, gpa: Allocator) void {
        self.verts.deinit(gpa);
        self.* = undefined;
    }

    fn plane(self: *const Polygon) Plane {
        const a = self.verts.items[0].p;
        const n = self.normal;
        return .{ .n = n, .w = n.dot(a) };
    }

    fn invert(self: *Polygon) void {
        std.mem.reverse(Vertex, self.verts.items);
        self.normal = self.normal.neg();
    }
};

const Plane = struct {
    n: Vec3,
    w: f64,

    fn invert(self: *Plane) void {
        self.n = self.n.neg();
        self.w = -self.w;
    }
};

pub const Node = struct {
    gpa: Allocator,
    eps: f64,
    has_plane: bool = false,
    plane: Plane = undefined,
    polygons: std.ArrayList(Polygon) = .empty,
    front: ?*Node = null,
    back: ?*Node = null,

    fn create(gpa: Allocator, eps: f64) Error!*Node {
        const n = try gpa.create(Node);
        n.* = .{ .gpa = gpa, .eps = eps };
        return n;
    }

    fn destroy(self: *Node) void {
        self.deinit();
        self.gpa.destroy(self);
    }

    fn deinit(self: *Node) void {
        destroyPolygons(self.gpa, &self.polygons);
        if (self.front) |n| n.destroy();
        if (self.back) |n| n.destroy();
        self.front = null;
        self.back = null;
    }

    fn build(self: *Node, polys: *std.ArrayList(Polygon)) Error!void {
        var input = polys.*;
        polys.* = .empty;
        defer destroyPolygons(self.gpa, &input);
        if (input.items.len == 0) return;
        if (!self.has_plane) {
            self.plane = input.items[0].plane();
            self.has_plane = true;
        }
        var front: std.ArrayList(Polygon) = .empty;
        defer destroyPolygons(self.gpa, &front);
        var back: std.ArrayList(Polygon) = .empty;
        defer destroyPolygons(self.gpa, &back);
        for (input.items) |*slot| {
            const p = slot.*;
            slot.* = .{};
            try self.partition(p, &self.polygons, &self.polygons, &front, &back);
        }
        if (front.items.len != 0) {
            if (self.front == null) self.front = try Node.create(self.gpa, self.eps);
            try self.front.?.build(&front);
        }
        if (back.items.len != 0) {
            if (self.back == null) self.back = try Node.create(self.gpa, self.eps);
            try self.back.?.build(&back);
        }
    }

    fn partition(
        self: *const Node,
        p: Polygon,
        coplanar_front: *std.ArrayList(Polygon),
        coplanar_back: *std.ArrayList(Polygon),
        front: *std.ArrayList(Polygon),
        back: *std.ArrayList(Polygon),
    ) Error!void {
        var owned = p;
        errdefer owned.deinit(self.gpa);
        var has_front = false;
        var has_back = false;
        for (p.verts.items) |v| {
            const t = self.plane.n.dot(v.p) - self.plane.w;
            has_front = has_front or t > self.eps;
            has_back = has_back or t < -self.eps;
        }
        if (!has_front or !has_back) {
            const target = if (has_front) front else if (has_back) back else
                if (self.plane.n.dot(p.normal) >= 0) coplanar_front else coplanar_back;
            try target.append(self.gpa, p);
            owned.verts = .empty;
            return;
        }
        var pf: Polygon = .{ .meta = p.meta, .normal = p.normal };
        defer pf.deinit(self.gpa);
        var pb: Polygon = .{ .meta = p.meta, .normal = p.normal };
        defer pb.deinit(self.gpa);
        const vs = p.verts.items;
        for (vs, 0..) |cur, i| {
            const next = vs[(i + 1) % vs.len];
            const dc = self.plane.n.dot(cur.p) - self.plane.w;
            const dn = self.plane.n.dot(next.p) - self.plane.w;
            if (dc >= -self.eps) try pf.verts.append(self.gpa, cur);
            if (dc <= self.eps) try pb.verts.append(self.gpa, cur);
            if ((dc > self.eps and dn < -self.eps) or (dc < -self.eps and dn > self.eps)) {
                const hit = Vertex{ .p = cur.p.lerp(next.p, dc / (dc - dn)) };
                try pf.verts.append(self.gpa, hit);
                try pb.verts.append(self.gpa, hit);
            }
        }
        const area_eps = self.eps * self.eps;
        if (polygonAreaSq(&pf) > area_eps * area_eps) {
            try front.append(self.gpa, pf);
            pf.verts = .empty;
        }
        if (polygonAreaSq(&pb) > area_eps * area_eps) {
            try back.append(self.gpa, pb);
            pb.verts = .empty;
        }
        owned.deinit(self.gpa);
    }

    fn clipTo(self: *Node, other: *const Node) Error!void {
        if (self.polygons.items.len != 0) self.polygons = try other.clipPolygons(&self.polygons);
        if (self.front) |child| try child.clipTo(other);
        if (self.back) |child| try child.clipTo(other);
    }

    fn clipPolygons(self: *const Node, list: *std.ArrayList(Polygon)) Error!std.ArrayList(Polygon) {
        var input = list.*;
        list.* = .empty;
        if (!self.has_plane or input.items.len == 0) return input;
        defer destroyPolygons(self.gpa, &input);
        var front: std.ArrayList(Polygon) = .empty;
        errdefer destroyPolygons(self.gpa, &front);
        var back: std.ArrayList(Polygon) = .empty;
        defer destroyPolygons(self.gpa, &back);
        for (input.items) |*slot| {
            const p = slot.*;
            slot.* = .{};
            try self.partition(p, &front, &back, &front, &back);
        }
        if (self.front) |child| front = try child.clipPolygons(&front);
        if (self.back) |child| {
            back = try child.clipPolygons(&back);
            try front.appendSlice(self.gpa, back.items);
            back.clearRetainingCapacity();
        }
        return front;
    }


    fn invert(self: *Node) void {
        if (self.has_plane) self.plane.invert();
        for (self.polygons.items) |*p| p.invert();
        if (self.front) |n| n.invert();
        if (self.back) |n| n.invert();
        const tmp = self.front;
        self.front = self.back;
        self.back = tmp;
    }

    fn takeAll(self: *Node) Error!std.ArrayList(Polygon) {
        var out: std.ArrayList(Polygon) = .empty;
        errdefer destroyPolygons(self.gpa, &out);
        try self.takeInto(&out);
        return out;
    }

    fn takeInto(self: *Node, out: *std.ArrayList(Polygon)) Error!void {
        try out.appendSlice(self.gpa, self.polygons.items);
        self.polygons.clearRetainingCapacity();
        if (self.front) |n| {
            try n.takeInto(out);
            n.destroy();
            self.front = null;
        }
        if (self.back) |n| {
            try n.takeInto(out);
            n.destroy();
            self.back = null;
        }
    }
};

fn polygonAreaSq(p: *const Polygon) f64 {
    if (p.verts.items.len < 3) return 0;
    var n = Vec3.zero;
    const a = p.verts.items[0].p;
    for (1..p.verts.items.len - 1) |i| n = n.add(p.verts.items[i].p.sub(a).cross(p.verts.items[i + 1].p.sub(a)));
    return n.lenSq();
}

fn destroyPolygons(gpa: Allocator, list: *std.ArrayList(Polygon)) void {
    for (list.items) |*p| p.deinit(gpa);
    list.clearRetainingCapacity();
    list.deinit(gpa);
}


pub fn makePolygon(gpa: Allocator, points: []const Vec3, meta: Meta) Error!Polygon {
    var p: Polygon = .{ .meta = meta };
    errdefer p.deinit(gpa);
    try p.verts.ensureTotalCapacity(gpa, points.len);
    for (points) |v| p.verts.appendAssumeCapacity(.{ .p = v });
    var n = Vec3.zero;
    for (1..points.len - 1) |i| n = n.add(points[i].sub(points[0]).cross(points[i + 1].sub(points[0])));
    p.normal = n.normalized();
    return p;
}

pub fn makeNode(gpa: Allocator, eps: f64) Error!*Node {
    return Node.create(gpa, eps);
}

pub fn destroyNode(node: *Node) void {
    node.destroy();
}

pub fn build(node: *Node, polys: *std.ArrayList(Polygon)) Error!void {
    try node.build(polys);
}

pub fn clipTo(node: *Node, other: *const Node) Error!void {
    try node.clipTo(other);
}

pub fn invert(node: *Node) void {
    node.invert();
}

pub fn takeAll(node: *Node) Error!std.ArrayList(Polygon) {
    return node.takeAll();
}

pub fn polygonDeinit(gpa: Allocator, p: *Polygon) void {
    p.deinit(gpa);
}
